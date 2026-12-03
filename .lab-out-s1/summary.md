# Degenerate lab

| row | small p95 | god p95 | god/small |
|---|---:|---:|---:|
| daemon.first_list_ms.idle.x0.02 | 269 | 186 | 0.69 |
| daemon.peers_listed_ms.idle.x0.02 | 385 | 2,309 | 6.00 **over 1.2x** |
| daemon.attach_us.idle.x0.02 | 2,833 | 6,288 | 2.22 **over 1.2x** |
| daemon.send_first_token_us.idle.x0.02 | 230,922 | 56,121 | 0.24 |
| daemon.rss_bytes.idle.x0.02 | 151,252,992 | 358,465,536 | 2.37 **over 1.2x** |

| part | scale | load | exit |
|---|---:|---|---:|
| daemon | 0.02 | idle | 0 |
