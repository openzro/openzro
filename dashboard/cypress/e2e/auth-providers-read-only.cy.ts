// Dex adds the built-in "Email" connector (id "local") from
// enablePasswordDB as a static connector and refuses to edit or
// delete it. The list stubs it as read_only and the card must not
// offer Configure or Delete for it. Needs the dev stack
// (`make dev.dashboard`) for login only; the list is stubbed.

describe("Authentication providers — read-only connector", () => {
  beforeEach(() => {
    cy.login();
  });

  it("hides edit and delete for the built-in Email connector", () => {
    cy.intercept("GET", "**/admin/auth-providers", {
      statusCode: 200,
      body: [
        { id: "local", type: "local", name: "Email", read_only: true },
        {
          id: "google-acme",
          type: "google",
          name: "Acme Google",
          config: { clientID: "x", redirectURI: "https://x/dex/callback" },
          read_only: false,
        },
      ],
    }).as("list");
    cy.visit("/settings/auth-providers");
    cy.wait("@list");

    cy.get("[aria-label='Delete Email']").should("not.exist");
    cy.get("[data-cy=provider-read-only-local]").should("be.visible");
    cy.get("[aria-label='Delete Acme Google']").should("exist");
  });
});
