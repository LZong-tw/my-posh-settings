# wsl-forward-proxy

A loopback HTTP CONNECT proxy for a WSL client that cannot open its own
outbound sockets. It is not part of the PowerShell profile.

| File | Role |
|---|---|
| `win-forward-proxy.js` | Listens on `127.0.0.1:27890` only. CONNECT gets a 10 s handshake timeout, both sockets are destroyed on error or close, and new tunnels stop at 64 active. Established tunnels are not idle-timed out. `GET /health` returns `{ok,active,limit}` and no destination. |
| `launcher.ps1` | Finds `node` on `PATH`, starts the script, and appends an exit code to the local exit log. |
| `health-check.ps1` | Anonymous direct TLS versus proxy CONNECT/TLS for several public sites. A port that accepts TCP but never answers CONNECT is a wedge, not healthy. It never stops a process. With `-TaskName`, only a refused port and zero established connections may start that task, at most 3 times per 6 hours. Optional `-WslDistro` probes the bridge from that distro; the bridge address is a parameter, not a hardcoded value. |

## Install

Copy this folder somewhere on the machine, then point a logon scheduled task at:

```powershell
pwsh -NoProfile -WindowStyle Hidden -File .\launcher.ps1
```

Run the health check on your own schedule. Pass `-TaskName` only if that task
should be started when the port is refused. Do not point it at an unrelated task.

```powershell
pwsh -NoProfile -File .\health-check.ps1 -TaskName '<your-task-name>'
```

```powershell
pwsh -NoProfile -File .\health-check.ps1 -SelfTest
```

Exit `2` means healthy, a first anomaly, backoff, or a verified recovery. Exit `0`
means the same anomaly class happened on two consecutive runs, or bounded
recovery is exhausted. One failure is recorded and looked up next run; it does
not alert by itself.

## Limits

- Bind address is fixed to `127.0.0.1`. It is not a general-purpose proxy.
- Plain HTTP forwarding is rejected. Only CONNECT and `GET /health` are served.
- Exit records are capped and contain an event name, code, and active count. They
  do not contain destinations, headers, or paths.
- State files live under `LOCALAPPDATA`, or `TEMP` if that is unset:
  `win-forward-proxy-exit.log`, `win-forward-proxy-health.json`,
  `win-forward-proxy-recover.json`, and a 24-line
  `win-forward-proxy-health-history.jsonl` with class and counts only.
- Direct failure of every target is an external outage. One target failing on
  both paths is a single-site problem. Local CONNECT success with bridge
  failure is a bridge problem. TCP success plus CONNECT timeout is a proxy wedge.
- A wedge or any listener that still has connections is never stopped or replaced.
- This folder does not register a scheduled task.
