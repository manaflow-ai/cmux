# Degenerate lab

| row | small p95 | god p95 | god/small |
|---|---:|---:|---:|
| daemon.first_list_ms.idle.x0.02 | 6,270 | 709 | 0.11 |
| daemon.peers_listed_ms.idle.x0.02 | 7,213 | 2,519 | 0.35 |
| daemon.attach_us.idle.x0.02 | 3,165 | 13,342 | 4.22 **over 1.2x** |
| daemon.send_first_token_us.idle.x0.02 | 116,991 | 112,952 | 0.97 |
| daemon.rss_bytes.idle.x0.02 | 139,915,264 | 394,297,344 | 2.82 **over 1.2x** |

| part | scale | load | exit |
|---|---:|---|---:|
| daemon | 0.02 | idle | 0 |
