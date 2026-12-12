import agents from "./assets/real-workflow-agents.webp";
import terminal from "./assets/real-workflow-terminal.webp";

export default function WorkflowPreviewImage({ workflow }: { workflow: "agents" | "terminal" }) {
  return <img className="imm-wf-real-img" src={workflow === "agents" ? agents : terminal} alt="" draggable={false} />;
}
