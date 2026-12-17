package cluster

import (
	"context"
	"net"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// gatedListener holds back Accept until gate is closed. The kernel still
// completes TCP handshakes meanwhile, so a Dial to it succeeds.
type gatedListener struct {
	net.Listener
	gate chan struct{}
	once sync.Once

	// dropped receives a value each time an accepted conn is closed.
	dropped chan struct{}
}

func (l *gatedListener) Accept() (net.Conn, error) {
	<-l.gate
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return &notifyCloseConn{Conn: conn, closed: l.dropped}, nil
}

type notifyCloseConn struct {
	net.Conn
	closed chan<- struct{}
}

func (c *notifyCloseConn) Close() error {
	select {
	case c.closed <- struct{}{}:
	default:
	}
	return c.Conn.Close()
}

func (l *gatedListener) open() { l.once.Do(func() { close(l.gate) }) }

func (l *gatedListener) Close() error {
	l.open()
	return l.Listener.Close()
}

// startGatedTransport is ListenAndServe with an accept loop that waits for
// the returned listener to be opened.
func startGatedTransport(t *testing.T) (*Transport, *gatedListener, *captureHandler) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	gated := &gatedListener{Listener: ln, gate: make(chan struct{}), dropped: make(chan struct{}, 1)}

	h := newCaptureHandler()
	tr := NewTransport("", ln.Addr().String(), h)
	tr.listener = gated
	ctx, cancel := context.WithCancel(context.Background())
	tr.cancel = func() {
		cancel()
		_ = gated.Close()
	}
	tr.wg.Add(1)
	go tr.acceptLoop(ctx)
	t.Cleanup(tr.Stop)
	return tr, gated, h
}

// requireSharedStream waits until both pods hold the two ends of one TCP
// connection, the one dialed by wantDialer, and checks it carries frames both
// ways.
func requireSharedStream(t *testing.T, a, b, wantDialer *Transport, ha, hb *captureHandler) {
	t.Helper()
	require.Eventually(t, func() bool {
		sa, sb := a.Stream(b.announceAddr), b.Stream(a.announceAddr)
		return sa != nil && sb != nil &&
			sa.conn.LocalAddr().String() == sb.conn.RemoteAddr().String() &&
			sa.conn.RemoteAddr().String() == sb.conn.LocalAddr().String()
	}, 5*time.Second, 5*time.Millisecond, "pods must converge on the same connection")

	sa, sb := a.Stream(b.announceAddr), b.Stream(a.announceAddr)
	accepted := sa
	if wantDialer == a {
		accepted = sb
	}
	require.Equal(t, accepted.conn.LocalAddr().String(), otherPod(wantDialer, a, b).announceAddr,
		"the surviving connection must be the one dialed by the lower address")

	gotA, gotB := len(ha.snapshot()), len(hb.snapshot())
	require.NoError(t, sa.Send(MsgWhoHas, []byte("from a")))
	require.NoError(t, sb.Send(MsgWhoHas, []byte("from b")))
	hb.waitFor(t, gotB+1, 5*time.Second)
	ha.waitFor(t, gotA+1, 5*time.Second)
}

func otherPod(p, a, b *Transport) *Transport {
	if p == a {
		return b
	}
	return a
}

func lowerAddr(a, b *Transport) *Transport {
	if a.announceAddr < b.announceAddr {
		return a
	}
	return b
}

// TestTransport_SimultaneousDialKeepsOneStream makes both pods register their
// own outbound stream before either one accepts the other's. Each pod used to
// keep its own and close the other's, which left them with none.
//
// The order is fixed: both dials return first, then the higher pod accepts,
// then the lower one.
func TestTransport_SimultaneousDialKeepsOneStream(t *testing.T) {
	lower, gateLower, hLower := startGatedTransport(t)
	higher, gateHigher, hHigher := startGatedTransport(t)
	if lowerAddr(lower, higher) != lower {
		lower, gateLower, hLower, higher, gateHigher, hHigher = higher, gateHigher, hHigher, lower, gateLower, hLower
	}

	start := make(chan struct{})
	errs := make(chan error, 2)
	for _, d := range []struct{ from, to *Transport }{{lower, higher}, {higher, lower}} {
		go func() {
			<-start
			_, err := d.from.Dial(context.Background(), d.to.announceAddr)
			errs <- err
		}()
	}
	close(start)
	require.NoError(t, <-errs)
	require.NoError(t, <-errs)

	gateHigher.open()
	requireSharedStream(t, lower, higher, lower, hLower, hHigher)

	gateLower.open()
	select {
	case <-gateLower.dropped:
	case <-time.After(5 * time.Second):
		t.Fatal("the lower pod must drop the connection the higher one dialed")
	}
	requireSharedStream(t, lower, higher, lower, hLower, hHigher)
}

// TestTransport_AcceptDuringDialKeepsOneStream covers the other order: one pod
// accepts the peer's stream while its own dial is still connecting.
func TestTransport_AcceptDuringDialKeepsOneStream(t *testing.T) {
	for _, tc := range []struct {
		name      string
		slowLower bool
	}{
		{"slow dialer has the lower address", true},
		{"slow dialer has the higher address", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a, gateA, ha := startGatedTransport(t)
			b, gateB, hb := startGatedTransport(t)
			slow := lowerAddr(a, b)
			if !tc.slowLower {
				slow = otherPod(slow, a, b)
			}
			fast := otherPod(slow, a, b)
			gateA.open()
			gateB.open()

			connecting, resume := make(chan struct{}), make(chan struct{})
			slow.dialer.ControlContext = func(context.Context, string, string, syscall.RawConn) error {
				close(connecting)
				<-resume
				return nil
			}
			errs := make(chan error, 1)
			go func() {
				_, err := slow.Dial(context.Background(), fast.announceAddr)
				errs <- err
			}()
			<-connecting

			_, err := fast.Dial(context.Background(), slow.announceAddr)
			require.NoError(t, err)
			require.Eventually(t, func() bool { return slow.Stream(fast.announceAddr) != nil },
				5*time.Second, time.Millisecond, "slow pod must accept the peer's stream")

			close(resume)
			require.NoError(t, <-errs)
			requireSharedStream(t, a, b, lowerAddr(a, b), ha, hb)
		})
	}
}
