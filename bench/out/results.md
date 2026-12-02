| series | runs | failed/timeout | wall median (ms) | wall p95 (ms) | wall min | wall max | on-chain median (s) | on-chain p95 (s) |
|---|---|---|---|---|---|---|---|---|
| reactive | 50 | 0 | 3698 | 4821 | 2812 | 4906 | 2 | 3 |
| keeper-1000 | 50 | 0 | 3557 | 13061 | 2674 | 16716 | 4 | 14 |
| keeper-100-tuned | 50 | 1 | 3175 | 4727 | 2516 | 8464 | 3 | 4 |

wall = freeze confirmation seen on the source chain -> enforcement confirmed on the destination chain.
on-chain = destination block timestamp minus source block timestamp (1 s resolution). Failed or timed-out runs (including RPC errors) are counted, not hidden.
