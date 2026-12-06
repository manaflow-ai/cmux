import{t as e}from"./entry.mjs";import"./format.mjs";import{g as t,o as n,s as r}from"./acpmux.mjs";var i=[t(`grep for foo\\_bar, not foo_bar, and keep ~~old~~ in the name`,9),n(`Searching for the escaped name.`,8),t(`set $x$ to 5, then:
    if a<b and #123 is open
    cost stays $5 | $10`,6),n(`Noted: both stay as you wrote them.`,5)],a=[t(`do these, in order:
1. rename user_id to account_id
2. run \`bun test\`
- then **ship** it`,9),n(`On it.`,8),t(`| flag | default |
| --- | --- |
| fast | on |`,6),n(`Both flags are set.`,5)],o=e({id:`agent-pane.prompt-markdown`,title:`Sent prompts: Markdown only when written in Markdown`,area:`Agent pane`,height:460,covers:[`agent-session/acpmux/conversation/PromptText.tsx#PromptTyped`,`agent-session/acpmux/conversation/promptMarkdown.ts`],variants:{plain:{note:`Plain prompts stay literal: the backslash in foo\\_bar stays, ~~old~~ is not struck through, $x$ is not math, and the indented lines keep their indent.`,snapshot:r(i)},markdown:{note:`Prompts written in Markdown render: an ordered and a bullet list, a code span, bold, and a pipe table.`,snapshot:r(a)}}});export{o as default};