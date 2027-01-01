# Phase 11: MCP tool server — decisions

Discussed with the owner on 27 December 2026.

- **The server is the connector.** It already serves the guest tools over MCP with the core's policy and journals each call before it runs. Phase 11 extends it rather than adding a Phoenix service.
- **Tasks (11.4).** KanbanOS and the Space create tasks over HTTP with a creator token of their own; Claude Duet takes them and reports through MCP tools; the creator reads the report back. A task's calls are journaled in its own session.
- **Approvals (11.1).** A call that the policy marks `ask` waits for the owner, who approves it on a page of the connector with the password and an authenticator code. Unanswered, it is refused.
- **Call identity (11.2, 11.3).** Each tool takes an optional `call_id`. A call with one is answered once: repeating it returns the recorded answer without running it again, and a dropped connection does not stop it.
- **Deployment.** Nothing is deployed in this phase. A scripted MCP client proves it on the server; the owner deploys and runs the live Claude Duet task later.
