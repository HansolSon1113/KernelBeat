import Foundation
import KBProtocol
import MCP

private let guide = """
KernelBeat runs code on a remote Jupyter kernel (Kaggle, Colab) and reports its state. The daemon keeps the session alive and \
collects logs, so never run code just to check status and never poll in a loop.
- Save reusable code as blocks/NAME.py in the workspace and run it with run(block=NAME). Only the upstream blocks that changed or \
have not run yet are run first, so never resend setup code. To change something, edit just that file.
- Block header: `# kb: desc=TEXT` / `# kb: needs=config,data provides=model params=lr:0.001,epochs:3 mode=thread`
- Blocks share variables. Use mode=process for multi-GPU or standalone scripts (no shared variables).
- Log metrics with kb.metric("model", step, total=N, loss=...), stages with kb.phase("preprocess"), tables and figures with \
kb.table(name, df) and kb.image(name, fig). External scripts can print `@kb metric model 120/5000 loss=0.34`.
- Move checkpoints, datasets and outputs with files(action="download"|"upload"); never print file contents to transfer them.
- For long jobs call wait(job, until="val/loss<0.3") once.
- For values you check often, add @kb.probe("name", every=30) functions in probes/NAME.py and call them with query.
"""

private func schema(_ properties: [String: Value], required: [String] = []) -> Value {
    ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })]
}

private func field(_ type: String, _ description: String) -> Value {
    ["type": .string(type), "description": .string(description)]
}

private let tools: [Tool] = [
    Tool(name: "status", description: "Query the kernel and summarize connection, GPU/RAM, running job, and latest metrics.",
         inputSchema: schema([:]), annotations: [.readOnly]),
    Tool(name: "run", description: "Run a block, one-off code, or a shell command as a background job. Waits up to `wait` seconds, then returns the result or progress.",
         inputSchema: schema([
            "block": field("string", "Block name in blocks/. Upstream blocks run too when needed"),
            "code": field("string", "One-off Python code. Returns the value of the last expression"),
            "command": field("string", "Shell command, e.g. torchrun --nproc_per_node=2 train.py"),
            "params": ["type": "object", "description": "Override block parameters"],
            "mode": ["type": "string", "enum": ["thread", "process"], "description": "For code only. Default thread"],
            "force": field("boolean", "Rerun even if fresh"),
            "wait": field("number", "Seconds to wait. Default 10"),
         ])),
    Tool(name: "wait", description: "Wait until a job ends or a condition is met. Call once instead of polling.",
         inputSchema: schema([
            "job": field("string", "Job id. Default: current job"),
            "until": field("string", "Metric condition, e.g. loss<0.3, resnet50.val/acc>=0.9, step>=500"),
            "timeout": field("number", "Max seconds. Default 300, max 3600"),
         ]), annotations: [.readOnly]),
    Tool(name: "query", description: "Run a probe (query function) registered on the kernel. Built in: system, vars, files(path), jobs.",
         inputSchema: schema([
            "name": field("string", "Probe name"),
            "args": ["type": "object", "description": "Probe arguments"],
            "max_chars": field("integer", "Max response characters. Default 2000"),
         ], required: ["name"])),
    Tool(name: "logs", description: "Read just the part of the stored logs you need. Works even after the kernel is gone.",
         inputSchema: schema([
            "job": field("string", "Job id"),
            "search": field("string", "Text to find"),
            "level": ["type": "string", "enum": ["debug", "info", "warn", "error"], "description": "This level and above"],
            "types": ["type": "array", "items": ["type": "string"], "description": "log, metric, progress, phase, params, table, image, text, artifact, job, error"],
            "src": field("string", "Source, e.g. stderr"),
            "lines": field("integer", "How many recent records. Default 60"),
            "before": field("integer", "Records before this number"),
            "max_chars": field("integer", "Max response characters. Default 2000"),
         ]), annotations: [.readOnly]),
    Tool(name: "metrics", description: "Last, min, max, and a condensed trend per metric series.",
         inputSchema: schema([
            "jobs": ["type": "array", "items": ["type": "string"], "description": "Job ids to compare. Default: latest job"],
            "src": field("string", "Model name"),
            "key": field("string", "Metric name, e.g. val/loss"),
            "points": field("integer", "Trend points. Default 12"),
            "max_chars": field("integer", "Max response characters. Default 2000"),
         ]), annotations: [.readOnly]),
    Tool(name: "blocks", description: "List reusable blocks and probes with description and state (fresh/stale/not run). Check this before writing new code.",
         inputSchema: schema([:]), annotations: [.readOnly]),
    Tool(name: "files", description: "List kernel folders, or copy files and folders between the kernel and the local workspace. Use this for checkpoints and datasets instead of printing file contents.",
         inputSchema: schema([
            "action": ["type": "string", "enum": ["list", "download", "upload"]],
            "path": field("string", "list, download: path on the kernel (default: working folder). upload: local path in the workspace"),
            "to": field("string", "Destination folder. download: local folder in the workspace. upload: folder on the kernel"),
            "overwrite": field("boolean", "Replace existing files. Default false"),
            "timeout": field("number", "Max seconds to wait. Default 300"),
         ], required: ["action"])),
    Tool(name: "control", description: "cancel: stop a job. interrupt: stop a cell run directly in the notebook. restart: restart the kernel (all variables are lost).",
         inputSchema: schema([
            "action": ["type": "string", "enum": ["cancel", "interrupt", "restart"]],
            "job": field("string", "Job id to cancel. Default: current job"),
         ], required: ["action"]), annotations: [.destructive]),
]

func serveMCP() async throws {
    Language.current = .en          // AI가 읽는 응답은 화면 언어와 관계없이 영어로 통일한다
    let server = Server(name: "kernelbeat", version: "0.1.0", instructions: guide)
    let actions = Tools(confined: true)
    for tool in tools {
        await server.addTool(tool) { arguments, _ in
            do {
                let values = try JSONValue.encode(arguments).objectValue ?? [:]
                return .text(try await actions.perform(tool.name, values))
            } catch {
                return .init(content: [.text(error.localizedDescription)], isError: true)
            }
        }
    }
    try await server.start(transport: StdioTransport())
    try await server.waitUntilFinished()
}
