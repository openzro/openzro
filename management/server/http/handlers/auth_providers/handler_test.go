package auth_providers

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"

	apiv2 "github.com/dexidp/dex/api/v2"
	"github.com/golang/mock/gomock"
	"github.com/gorilla/mux"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/test/bufconn"

	"github.com/openzro/openzro/management/server/activity"
	nbcontext "github.com/openzro/openzro/management/server/context"
	"github.com/openzro/openzro/management/server/dex_proxy"
	"github.com/openzro/openzro/management/server/permissions"
)

// fakeDex is a minimal in-memory Dex for handler tests. Lives
// here rather than importing dex_proxy's test fake so each
// package's tests stay independent.
type fakeDex struct {
	apiv2.UnimplementedDexServer
	mu         sync.Mutex
	connectors []*apiv2.Connector
	// static marks connector IDs Dex loaded from its config file
	// (or the built-in "local" one from enablePasswordDB). Real Dex
	// refuses writes to them with a plain error, which gRPC turns
	// into codes.Unknown; the fake mirrors that wording.
	static map[string]bool
}

func (f *fakeDex) ListConnectors(_ context.Context, _ *apiv2.ListConnectorReq) (*apiv2.ListConnectorResp, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return &apiv2.ListConnectorResp{Connectors: append([]*apiv2.Connector(nil), f.connectors...)}, nil
}

func (f *fakeDex) CreateConnector(_ context.Context, req *apiv2.CreateConnectorReq) (*apiv2.CreateConnectorResp, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, c := range f.connectors {
		if c.GetId() == req.GetConnector().GetId() {
			return &apiv2.CreateConnectorResp{AlreadyExists: true}, nil
		}
	}
	f.connectors = append(f.connectors, req.GetConnector())
	return &apiv2.CreateConnectorResp{}, nil
}

func (f *fakeDex) UpdateConnector(_ context.Context, req *apiv2.UpdateConnectorReq) (*apiv2.UpdateConnectorResp, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.static[req.GetId()] {
		return nil, fmt.Errorf("update connector: static connectors: read-only cannot update connector")
	}
	for _, c := range f.connectors {
		if c.GetId() == req.GetId() {
			c.Type = req.GetNewType()
			c.Name = req.GetNewName()
			c.Config = req.GetNewConfig()
			return &apiv2.UpdateConnectorResp{}, nil
		}
	}
	return &apiv2.UpdateConnectorResp{NotFound: true}, nil
}

func (f *fakeDex) DeleteConnector(_ context.Context, req *apiv2.DeleteConnectorReq) (*apiv2.DeleteConnectorResp, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.static[req.GetId()] {
		return nil, fmt.Errorf("delete connector: static connectors: read-only cannot delete connector")
	}
	for i, c := range f.connectors {
		if c.GetId() == req.GetId() {
			f.connectors = append(f.connectors[:i], f.connectors[i+1:]...)
			return &apiv2.DeleteConnectorResp{}, nil
		}
	}
	return &apiv2.DeleteConnectorResp{NotFound: true}, nil
}

// recordedEvent is one activity event the handler emitted.
type recordedEvent struct {
	initiatorID, targetID, accountID string
	code                             activity.Activity
	meta                             map[string]any
}

type fixture struct {
	router *mux.Router
	dex    *fakeDex
	mu     sync.Mutex
	events []recordedEvent
}

func (f *fixture) emit(_ context.Context, initiatorID, targetID, accountID string,
	code activity.Activity, meta map[string]any) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.events = append(f.events, recordedEvent{initiatorID, targetID, accountID, code, meta})
}

func (f *fixture) recorded() []recordedEvent {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]recordedEvent(nil), f.events...)
}

func newFixture(t *testing.T, allowAdmin bool, withDex bool) *fixture {
	t.Helper()
	ctrl := gomock.NewController(t)
	t.Cleanup(ctrl.Finish)
	perms := permissions.NewMockManager(ctrl)
	perms.EXPECT().
		ValidateUserPermissions(gomock.Any(), gomock.Any(), gomock.Any(), gomock.Any(), gomock.Any()).
		Return(allowAdmin, nil).
		AnyTimes()

	var client *dex_proxy.Client
	var fake *fakeDex
	if withDex {
		lis := bufconn.Listen(1024 * 1024)
		srv := grpc.NewServer()
		fake = &fakeDex{}
		apiv2.RegisterDexServer(srv, fake)
		go func() { _ = srv.Serve(lis) }()
		t.Cleanup(srv.Stop)

		conn, err := grpc.NewClient("passthrough://bufnet",
			grpc.WithContextDialer(func(_ context.Context, _ string) (net.Conn, error) { return lis.Dial() }),
			grpc.WithTransportCredentials(insecure.NewCredentials()),
		)
		require.NoError(t, err)
		t.Cleanup(func() { _ = conn.Close() })
		client = dex_proxy.NewWithConn(conn)
	}

	f := &fixture{router: mux.NewRouter(), dex: fake}
	AddEndpoints(perms, client, f.emit, f.router)
	return f
}

func withAuth(req *http.Request) *http.Request {
	return nbcontext.SetUserAuthInRequest(req, nbcontext.UserAuth{
		AccountId: "test-acct", UserId: "test-user",
	})
}

func encodeBody(t *testing.T, b requestBody) *bytes.Buffer {
	t.Helper()
	raw, err := json.Marshal(b)
	require.NoError(t, err)
	return bytes.NewBuffer(raw)
}

func validBody() requestBody {
	return requestBody{
		ID:     "google-acme",
		Type:   "google",
		Name:   "Acme Google",
		Config: json.RawMessage(`{"clientID":"x","clientSecret":"y","redirectURI":"https://app.example.com/dex/callback"}`),
	}
}

func TestList(t *testing.T) {
	f := newFixture(t, true, true)
	for _, name := range []string{"a", "b"} {
		body := validBody()
		body.ID = name
		req := withAuth(httptest.NewRequest(http.MethodPost, "/admin/auth-providers", encodeBody(t, body)))
		f.router.ServeHTTP(httptest.NewRecorder(), req)
	}
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodGet, "/admin/auth-providers", nil)))
	require.Equal(t, http.StatusOK, rr.Code)
	var rows []responseBody
	require.NoError(t, json.NewDecoder(rr.Body).Decode(&rows))
	assert.Len(t, rows, 2)
}

func TestCreate(t *testing.T) {
	f := newFixture(t, true, true)
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, validBody()))))
	require.Equal(t, http.StatusCreated, rr.Code, "body=%s", rr.Body.String())
	var got responseBody
	require.NoError(t, json.NewDecoder(rr.Body).Decode(&got))
	assert.Equal(t, "google-acme", got.ID)
	assert.Equal(t, "google", got.Type)
}

func TestCreate_DuplicateIDReturns409(t *testing.T) {
	f := newFixture(t, true, true)
	body := validBody()
	first := httptest.NewRecorder()
	f.router.ServeHTTP(first, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, body))))
	require.Equal(t, http.StatusCreated, first.Code)
	second := httptest.NewRecorder()
	f.router.ServeHTTP(second, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, body))))
	assert.Equal(t, http.StatusConflict, second.Code)
}

func TestCreate_RequiresAdmin(t *testing.T) {
	f := newFixture(t, false, true)
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, validBody()))))
	assert.Equal(t, http.StatusForbidden, rr.Code)
}

func TestCreate_RejectsMissingFields(t *testing.T) {
	f := newFixture(t, true, true)
	cases := []struct {
		name string
		raw  string
	}{
		{"missing-id", `{"type":"google","config":{"x":1}}`},
		{"missing-type", `{"id":"g","config":{"x":1}}`},
		{"missing-config", `{"id":"g","type":"google"}`},
		{"null-config", `{"id":"g","type":"google","config":null}`},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			rr := httptest.NewRecorder()
			f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodPost,
				"/admin/auth-providers", bytes.NewBufferString(c.raw))))
			assert.Equal(t, http.StatusBadRequest, rr.Code, "body=%s", rr.Body.String())
		})
	}
}

func TestUpdate(t *testing.T) {
	f := newFixture(t, true, true)
	create := httptest.NewRecorder()
	f.router.ServeHTTP(create, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, validBody()))))
	require.Equal(t, http.StatusCreated, create.Code)

	updated := validBody()
	updated.Name = "renamed"
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodPut,
		"/admin/auth-providers/google-acme", encodeBody(t, updated))))
	require.Equal(t, http.StatusOK, rr.Code, "body=%s", rr.Body.String())
	var got responseBody
	require.NoError(t, json.NewDecoder(rr.Body).Decode(&got))
	assert.Equal(t, "renamed", got.Name)
}

func TestUpdate_NotFound(t *testing.T) {
	f := newFixture(t, true, true)
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodPut,
		"/admin/auth-providers/ghost", encodeBody(t, validBody()))))
	assert.Equal(t, http.StatusNotFound, rr.Code)
}

func TestDelete(t *testing.T) {
	f := newFixture(t, true, true)
	create := httptest.NewRecorder()
	f.router.ServeHTTP(create, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, validBody()))))
	require.Equal(t, http.StatusCreated, create.Code)

	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodDelete,
		"/admin/auth-providers/google-acme", nil)))
	assert.Equal(t, http.StatusNoContent, rr.Code)

	list := httptest.NewRecorder()
	f.router.ServeHTTP(list, withAuth(httptest.NewRequest(http.MethodGet, "/admin/auth-providers", nil)))
	var rows []responseBody
	require.NoError(t, json.NewDecoder(list.Body).Decode(&rows))
	assert.Empty(t, rows)
}

func TestDelete_NotFound(t *testing.T) {
	f := newFixture(t, true, true)
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodDelete,
		"/admin/auth-providers/ghost", nil)))
	assert.Equal(t, http.StatusNotFound, rr.Code)
}

func TestNoDex_Returns503(t *testing.T) {
	// Routes are registered but the handler returns 503 when
	// the dex client is nil. The dashboard renders an "IdP not
	// configured" empty state from this signal.
	f := newFixture(t, true, false)
	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodGet, "/admin/auth-providers", nil)))
	assert.Equal(t, http.StatusServiceUnavailable, rr.Code)
}

// addStatic seeds a connector the way Dex exposes a static one:
// listed like any other, but every write is refused.
func (f *fakeDex) addStatic(c *apiv2.Connector) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.static == nil {
		f.static = map[string]bool{}
	}
	f.static[c.GetId()] = true
	f.connectors = append(f.connectors, c)
}

// Regression: deleting or editing a static connector (the built-in
// "Email" one from enablePasswordDB, or any connector declared in
// Dex's config file) returned 500 because Dex's refusal arrives as
// codes.Unknown and fell through to the generic error path.
func TestStaticConnector_WritesReturn409(t *testing.T) {
	cases := []struct {
		name   string
		method string
		body   func(t *testing.T) *bytes.Buffer
	}{
		{"delete", http.MethodDelete, func(*testing.T) *bytes.Buffer { return nil }},
		{"update", http.MethodPut, func(t *testing.T) *bytes.Buffer { return encodeBody(t, validBody()) }},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := newFixture(t, true, true)
			f.dex.addStatic(&apiv2.Connector{Id: "local", Type: "local", Name: "Email"})
			var req *http.Request
			if b := c.body(t); b != nil {
				req = httptest.NewRequest(c.method, "/admin/auth-providers/local", b)
			} else {
				req = httptest.NewRequest(c.method, "/admin/auth-providers/local", nil)
			}
			rr := httptest.NewRecorder()
			f.router.ServeHTTP(rr, withAuth(req))
			assert.Equal(t, http.StatusConflict, rr.Code, "body=%s", rr.Body.String())
			assert.Contains(t, rr.Body.String(), "read-only")
		})
	}
}

func TestList_MarksLocalConnectorReadOnly(t *testing.T) {
	f := newFixture(t, true, true)
	f.dex.addStatic(&apiv2.Connector{Id: "local", Type: "local", Name: "Email"})
	create := httptest.NewRecorder()
	f.router.ServeHTTP(create, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, validBody()))))
	require.Equal(t, http.StatusCreated, create.Code)

	rr := httptest.NewRecorder()
	f.router.ServeHTTP(rr, withAuth(httptest.NewRequest(http.MethodGet, "/admin/auth-providers", nil)))
	require.Equal(t, http.StatusOK, rr.Code)
	var rows []responseBody
	require.NoError(t, json.NewDecoder(rr.Body).Decode(&rows))
	got := map[string]bool{}
	for _, r := range rows {
		got[r.ID] = r.ReadOnly
	}
	assert.Equal(t, map[string]bool{"local": true, "google-acme": false}, got)
}

// TestWrites_EmitAuditEvents: every successful change to an identity
// provider lands in the activity log, so an IdP added or swapped
// through the dashboard is visible in the audit trail. The event
// names the connector and never carries its config (client secrets,
// bind passwords).
func TestWrites_EmitAuditEvents(t *testing.T) {
	f := newFixture(t, true, true)

	create := httptest.NewRecorder()
	f.router.ServeHTTP(create, withAuth(httptest.NewRequest(http.MethodPost,
		"/admin/auth-providers", encodeBody(t, validBody()))))
	require.Equal(t, http.StatusCreated, create.Code, "body=%s", create.Body.String())

	updated := validBody()
	updated.Name = "renamed"
	update := httptest.NewRecorder()
	f.router.ServeHTTP(update, withAuth(httptest.NewRequest(http.MethodPut,
		"/admin/auth-providers/google-acme", encodeBody(t, updated))))
	require.Equal(t, http.StatusOK, update.Code, "body=%s", update.Body.String())

	del := httptest.NewRecorder()
	f.router.ServeHTTP(del, withAuth(httptest.NewRequest(http.MethodDelete,
		"/admin/auth-providers/google-acme", nil)))
	require.Equal(t, http.StatusNoContent, del.Code)

	got := f.recorded()
	require.Len(t, got, 3)
	want := []struct {
		code activity.Activity
		meta map[string]any
	}{
		{activity.AuthProviderCreated, map[string]any{"id": "google-acme", "type": "google", "name": "Acme Google"}},
		{activity.AuthProviderUpdated, map[string]any{"id": "google-acme", "type": "google", "name": "renamed"}},
		{activity.AuthProviderDeleted, map[string]any{"id": "google-acme"}},
	}
	for i, w := range want {
		assert.Equal(t, w.code, got[i].code, "event %d", i)
		assert.Equal(t, "test-user", got[i].initiatorID, "event %d", i)
		assert.Equal(t, "google-acme", got[i].targetID, "event %d", i)
		assert.Equal(t, "test-acct", got[i].accountID, "event %d", i)
		assert.Equal(t, w.meta, got[i].meta, "event %d", i)
	}
}

// TestFailedWrites_EmitNoAuditEvent: a refused or failed change did
// not happen, so it must not show up in the activity log as if it had.
func TestFailedWrites_EmitNoAuditEvent(t *testing.T) {
	cases := []struct {
		name   string
		admin  bool
		seed   func(f *fixture)
		method string
		path   string
		body   bool
		status int
	}{
		{"create-not-admin", false, nil, http.MethodPost, "/admin/auth-providers", true, http.StatusForbidden},
		{"create-invalid", true, nil, http.MethodPost, "/admin/auth-providers", false, http.StatusBadRequest},
		{"update-not-found", true, nil, http.MethodPut, "/admin/auth-providers/ghost", true, http.StatusNotFound},
		{"delete-not-found", true, nil, http.MethodDelete, "/admin/auth-providers/ghost", false, http.StatusNotFound},
		{"delete-static", true, func(f *fixture) {
			f.dex.addStatic(&apiv2.Connector{Id: "local", Type: "local", Name: "Email"})
		}, http.MethodDelete, "/admin/auth-providers/local", false, http.StatusConflict},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := newFixture(t, c.admin, true)
			if c.seed != nil {
				c.seed(f)
			}
			req := httptest.NewRequest(c.method, c.path, bytes.NewBufferString(`{}`))
			if c.body {
				req = httptest.NewRequest(c.method, c.path, encodeBody(t, validBody()))
			}
			rr := httptest.NewRecorder()
			f.router.ServeHTTP(rr, withAuth(req))
			require.Equal(t, c.status, rr.Code, "body=%s", rr.Body.String())
			assert.Empty(t, f.recorded())
		})
	}
}
