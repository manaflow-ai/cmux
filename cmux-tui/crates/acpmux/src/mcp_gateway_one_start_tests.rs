use super::*;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// A stdio MCP server like `cmux mcp serve` that writes one line to `$STARTS` as it starts: the
/// file's lines are the server processes the gateway started. A call answers the folder it runs
/// in and the session of its env.
const COUNTED: &str = r#"
import json, os, sys
with open(os.environ["STARTS"], "a") as starts:
    starts.write(f"{os.getpid()}\n")
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m:
        continue
    method, i = m.get("method"), m["id"]
    if method == "initialize":
        out = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake"}}
    elif method == "tools/list":
        out = {"tools": [{"name": "who", "inputSchema": {"type": "object"}}]}
    else:
        out = {"content": [{"type": "text", "text": f"{os.environ['CMUX_AGENT_SESSION']} {os.getcwd()}"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": out}), flush=True)
"#;

/// Chat `session`'s launch in its own folder `dir`, as acpmux makes one: the same command and
/// env as every other chat's but for its session and its folder.
fn launch_in(dir: &Path, session: &str, starts: &Path) -> Launch {
    Launch {
        command: "python3".into(),
        args: vec!["-c".into(), COUNTED.into()],
        env: vec![
            ("STARTS".into(), starts.display().to_string()),
            ("CMUX_AGENT_SESSION".into(), session.into()),
        ],
        cwd: Some(dir.to_owned()),
    }
}

async fn rpc(g: &Gateway, session: &str, message: Value) -> Value {
    let auth = g.endpoint(session).authorization;
    let body = message.to_string();
    let port = g.port();
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.expect("connects");
    let head = format!(
        "POST /mcp/{session} HTTP/1.1\r\ncontent-length: {}\r\nauthorization: {auth}\r\ncontent-type: application/json\r\nhost: 127.0.0.1:{port}\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body.as_bytes()).await.unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).await.unwrap();
    let (head, body) = answer.split_once("\r\n\r\n").unwrap_or((&answer, ""));
    assert!(head.lines().next().unwrap_or("").contains("200"), "{head}: {body}");
    serde_json::from_str(body).expect("one JSON message")
}

fn started(starts: &Path) -> usize {
    std::fs::read_to_string(starts).map_or(0, |text| text.lines().count())
}

/// `chats` new chats, each in its own folder, registered and then started by their harnesses
/// (`initialize`, then `tools/list`) all at once, as after an app relaunch or a daemon restart.
/// Answers the server processes started and the chats holding one once every start is answered.
async fn start_together(chats: usize) -> (usize, usize) {
    let home = tempfile::tempdir().unwrap();
    let starts = home.path().join("starts");
    let g = bind_at(
        home.path(),
        home.path().join("d.sock"),
        IDLE_STOP,
        Duration::from_millis(50),
        Duration::ZERO,
    )
    .await
    .expect("gateway binds");
    let sessions: Vec<String> = (0..chats).map(|i| format!("chat-{i}")).collect();
    for session in &sessions {
        let dir = home.path().join("folders").join(session);
        std::fs::create_dir_all(&dir).unwrap();
        assert!(g.register(session, launch_in(&dir, session, &starts)).is_some());
    }
    let client = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}});
    let answers = futures::future::join_all(sessions.iter().map(|session| {
        let (g, client) = (&g, &client);
        async move {
            let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": client});
            let init = rpc(g, session, init).await;
            let list = json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}});
            (init, rpc(g, session, list).await)
        }
    }))
    .await;
    // Every chat's harness got the server's own answers, whoever's server gave them.
    for (init, list) in &answers {
        assert_eq!(init.pointer("/result/serverInfo/name"), Some(&json!("fake")), "{init}");
        assert_eq!(list.pointer("/result/tools/0/name"), Some(&json!("who")), "{list}");
    }
    let counts = (started(&starts), g.running());
    // What a chat can do is unchanged: its first call runs its own server, in its own folder,
    // as its own session.
    let last = sessions.last().expect("a chat");
    let before = started(&starts);
    let call = json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "who", "arguments": {}}});
    let answer = rpc(&g, last, call).await;
    let said = answer.pointer("/result/content/0/text").and_then(Value::as_str).unwrap_or_default();
    let folder = home.path().join("folders").join(last).canonicalize().unwrap();
    assert_eq!(said, format!("{last} {}", folder.display()), "{answer}");
    assert!(started(&starts) <= before + 1, "a call starts at most the chat's own server");
    assert!(g.server_pid(last).await.is_some(), "the chat that called holds its server");
    counts
}

/// The most servers one shape's chats start between them, however many they are: one ahead of
/// its harness (`Gateway::prestart`), and one each for `initialize` and `tools/list` when the
/// chat that asks first is not the one that already runs a server.
const ONE_SHAPE: usize = 3;

/// The regression of 2026-12-06 (86 `cmux mcp serve` processes beside about 200 restarted chats,
/// none of which had called a tool): chats of one launch in different folders each started and
/// kept a server to answer their harness's start. The servers started do not grow with the chats:
/// counted at 2 and at 200, never timed.
#[tokio::test]
async fn chats_in_their_own_folders_that_start_together_share_their_start_servers() {
    let (few_started, few_held) = start_together(2).await;
    let (many_started, many_held) = start_together(200).await;
    eprintln!(
        "start servers: 2 chats started {few_started} and hold {few_held}; 200 chats started {many_started} and hold {many_held}"
    );
    assert!(few_started <= 2 && few_held <= 2, "2 chats: {few_started} started, {few_held} held");
    assert!(
        many_started <= ONE_SHAPE && many_held <= ONE_SHAPE,
        "200 chats of one shape started {many_started} servers and hold {many_held}"
    );
}

/// The folder is not part of a chat's shape, and everything else of its launch still is: another
/// env is another server, so another shape, in the same folder or not.
#[tokio::test]
async fn a_shape_leaves_out_the_folder_and_nothing_else() {
    let home = tempfile::tempdir().unwrap();
    let starts = home.path().join("starts");
    let g = bind_at(
        home.path(),
        home.path().join("d.sock"),
        IDLE_STOP,
        Duration::from_millis(50),
        Duration::ZERO,
    )
    .await
    .expect("gateway binds");
    let (here, there) = (home.path().join("here"), home.path().join("there"));
    g.keep("chat-a", launch_in(&here, "chat-a", &starts)).unwrap();
    g.keep("chat-b", launch_in(&there, "chat-b", &starts)).unwrap();
    let mut other = launch_in(&here, "chat-c", &starts);
    other.env.push(("ANOTHER".into(), "1".into()));
    g.keep("chat-c", other).unwrap();
    let shape = |session: &str| {
        let chat = g.chat(session).unwrap();
        let launch = chat.kept.lock().unwrap().launch.clone();
        chat.shape(&launch)
    };
    assert_eq!(shape("chat-a"), shape("chat-b"), "another folder is the same shape");
    assert_ne!(shape("chat-a"), shape("chat-c"), "another env is another shape");
}

/// A lead whose server gives no answer to share leaves the chats waiting for it to their own
/// servers: each is answered, none waits behind another.
#[tokio::test]
async fn a_lead_with_nothing_to_share_leaves_each_chat_its_own_server() {
    let home = tempfile::tempdir().unwrap();
    let starts = home.path().join("starts");
    let g = bind_at(
        home.path(),
        home.path().join("d.sock"),
        IDLE_STOP,
        Duration::from_millis(50),
        Duration::ZERO,
    )
    .await
    .expect("gateway binds");
    g.keep("chat-x", launch_in(home.path(), "chat-x", &starts)).unwrap();
    g.keep("chat-y", launch_in(home.path(), "chat-y", &starts)).unwrap();
    let (x, y) = (g.chat("chat-x").unwrap(), g.chat("chat-y").unwrap());
    let Err(Some(lead)) = x.one_start("tools/list", &json!({})).await else {
        panic!("the first chat to ask leads its shape");
    };
    let waiting = tokio::spawn(async move { y.one_start("tools/list", &json!({})).await.is_err() });
    tokio::task::yield_now().await;
    drop(lead);
    assert!(waiting.await.unwrap(), "no shared answer: the chat asks its own server");
    // The lead is gone from the list: the next chat to ask leads again.
    assert!(matches!(x.one_start("tools/list", &json!({})).await, Err(Some(_))));
}
