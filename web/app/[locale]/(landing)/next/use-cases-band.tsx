import { ClaudeMark } from "./live-demo/brand-marks";

/**
 * 3-column cropped macro-UI Use Cases band matched to Lucas's reference screenshot:
 * crisp zoomed-in UI fragments bleeding cleanly off the card edges + pure editorial captions.
 */
export function UseCasesBand() {
  return (
    <section className="next-band next-uc-section">
      <h2 className="next-uc-title">How people use cmux</h2>

      <div className="next-uc-grid">
        {/* Card 1: Macro zoomed Git Diff */}
        <article className="next-uc-card">
          <div className="next-uc-visual" aria-hidden="true">
            <div className="uc-macro-diff">
              <div className="uc-diff-bar">
                <span className="uc-branch">fix/pane-drag</span>
                <span className="uc-add">+24</span>
                <span className="uc-del">-6</span>
              </div>
              <div className="uc-diff-file">⌄ &nbsp;src/pane-tree.ts</div>
              <div className="uc-code-lines">
                <div className="uc-line">
                  <i>16</i>
                  <span>const zone = computeDropZone(</span>
                </div>
                <div className="uc-line">
                  <i>17</i>
                  <span>&nbsp;&nbsp;pointer, targetRect, header</span>
                </div>
                <div className="uc-line del">
                  <i>18</i>
                  <span>- return replacePane(root, tab)</span>
                </div>
                <div className="uc-line add">
                  <i>18</i>
                  <span>+ return moveTabWithDrop(</span>
                </div>
                <div className="uc-line add">
                  <i>19</i>
                  <span>+ &nbsp;&nbsp;root, source, target, zone</span>
                </div>
                <div className="uc-line">
                  <i>20</i>
                  <span>&nbsp;&nbsp;);</span>
                </div>
              </div>
            </div>
          </div>
          <h3 className="next-uc-h">Ship from issue to PR</h3>
          <p className="next-uc-p">
            Keep the agent thread, terminal, git diff, and localhost preview side by side in one
            workspace per branch.
          </p>
        </article>

        {/* Card 2: Macro zoomed Chief iMessage + Opus composer */}
        <article className="next-uc-card">
          <div className="next-uc-visual" aria-hidden="true">
            <div className="uc-macro-chief">
              <div className="uc-imsg-out">Send Gemini on the layout fix</div>
              <div className="uc-imsg-in">
                <span className="uc-ch">CH</span>
                <div className="uc-imsg-bubble">
                  Started in <u>layout-fix</u>. It will verify the diff and ping you here.
                </div>
              </div>
              <div className="uc-comp-zoom">
                <div className="uc-comp-line">Draft the release notes from this PR.</div>
                <div className="uc-comp-bar">
                  <span className="uc-comp-model">
                    <ClaudeMark size={13} />
                    <b>Opus 5.5</b>
                    <span>High</span>
                  </span>
                  <span className="uc-comp-send">↑</span>
                </div>
              </div>
            </div>
          </div>
          <h3 className="next-uc-h">Run agents in parallel</h3>
          <p className="next-uc-p">
            Message Chief to spin up Claude Code, Codex, Gemini, or OpenCode in their own workspaces
            while you stay on your main thread.
          </p>
        </article>

        {/* Card 3: Macro zoomed Sidebar NeedsYouGlow pills */}
        <article className="next-uc-card">
          <div className="next-uc-visual" aria-hidden="true">
            <div className="uc-macro-sidebar">
              <div className="uc-sb-kicker">Workspaces</div>
              <div className="uc-sb-item">
                <span>Idempotent Stripe webhooks</span>
                <i className="uc-dot" />
              </div>
              <div className="uc-sb-item">
                <span>Profile slow memberships query</span>
                <i className="uc-spin" />
              </div>
              <div className="uc-sb-item glow-p">
                <span>Apple Pay express checkout</span>
              </div>
              <div className="uc-sb-item glow-p">
                <span>Fix 1-cent VAT rounding</span>
              </div>
              <div className="uc-sb-item glow-a">
                <span>eu-west staging</span>
              </div>
            </div>
          </div>
          <h3 className="next-uc-h">Triage without tab overload</h3>
          <p className="next-uc-p">
            Group workspaces into Spaces and connect remote SSH or Cloud machines. Notification
            rings pull you back only when an agent needs input.
          </p>
        </article>
      </div>
    </section>
  );
}
