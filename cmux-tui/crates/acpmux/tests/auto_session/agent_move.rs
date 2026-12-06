//! Which chats an agent may move (`_acpmux/chat_move`, `chat_place::in_tree_of`): its own, one
//! it created, its sub-sessions and forks and theirs in turn. Leo, on the refusal "an agent may
//! move only its own chat": "this feels too restrictive". Any other chat is the person's, and the
//! refusal names the person's command.

use super::access::new_chat;
use super::client::Client;
use super::*;

const MOVE: &str = "_acpmux/chat_move";

/// `session/new` on `agent`'s connection: a chat that agent created.
async fn created_by(agent: &mut Client, rig: &Rig) -> String {
    let made = agent
        .reply("session/new", json!({"cwd": rig.work, "mcpServers": []}))
        .await
        .expect("the agent's session/new");
    made["sessionId"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn an_agent_moves_the_chats_in_its_tree_and_is_refused_the_rest() {
    let _hermetic = &HERMETIC;
    let mut rig = Rig::new().await;
    let own = new_chat(&mut rig).await;
    let outsider = new_chat(&mut rig).await;

    // own's agent creates kid; kid's agent creates grandkid; the person forks own.
    let mut agent = Client::agent_of(&rig.hub, &own).await;
    let kid = created_by(&mut agent, &rig).await;
    let mut kids_agent = Client::agent_of(&rig.hub, &kid).await;
    let grandkid = created_by(&mut kids_agent, &rig).await;
    let forked = rig.call("session/fork", json!({"sessionId": own, "cwd": rig.work})).await;
    let fork = forked["sessionId"].as_str().expect("the fork's id").to_owned();

    // Asked to stay Local, a chat in the tree is already there; any other chat is refused first.
    for (who, id) in [("own", &own), ("created", &kid), ("grandchild", &grandkid), ("fork", &fork)]
    {
        let done = agent.reply(MOVE, json!({"sessionId": id, "on": "local"})).await;
        let done = done.unwrap_or_else(|e| panic!("{who} was refused to its agent: {e}"));
        assert_eq!(done["status"], "already", "{who}: {done}");
    }
    // The person's chat, and the maker of the asking agent's chat, are not the agent's.
    for (asker, id) in [(&mut agent, &outsider), (&mut kids_agent, &own)] {
        let refused = asker
            .reply(MOVE, json!({"sessionId": id, "on": "cloud"}))
            .await
            .expect_err("a chat outside the tree was moved by an agent");
        assert_eq!(refused["data"]["reason"], "chat_move.not_own_chat", "{refused}");
        let words = refused["message"].as_str().unwrap_or_default();
        assert!(words.contains("a chat it created"), "{words}");
        assert!(words.contains("cmux chat move"), "the person's command: {words}");
    }
    assert!(rig.store.peek(&outsider).is_none(), "the person's chat stayed");
}
