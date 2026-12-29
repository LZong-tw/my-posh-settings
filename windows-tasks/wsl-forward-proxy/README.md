# wsl-forward-proxy

A loopback HTTP CONNECT proxy for a WSL client that cannot open its own
outbound sockets. It is not part of the PowerShell profile.

| File | Role |
|---|---|
| `win-forward-proxy.js` | Listens on `127.0.0.1:27890` only. CONNECT gets a 10 s handshake timeout, both sockets are destroyed on error or close, and new tunnels stop at 64 active. Established tunnels are not idle-timed out. `GET /health` returns `{ok,active,limit}` and no destination. |
| `launcher.ps1` | Finds `node` on `PATH`, starts the script, and appends an exit code to the local exit log. |
| `health-check.ps1` | Probes `127.0.0.1` only. A listening process is never stopped. With `-TaskName`, a refused port may start that scheduled task, at most 3 times per 6 hours, with 2 / 10 / 30 minute backoff. Without `-TaskName` it only reports. |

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

Exit `2` means healthy, backing off, or recovered. Exit `0` means a person should
look: the listener is wedged, recovery is exhausted, or the task could not start.

## Limits

- Bind address is fixed to `127.0.0.1`. It is not a general-purpose proxy.
- Plain HTTP forwarding is rejected. Only CONNECT and `GET /health` are served.
- Exit records are capped and contain an event name, code, and active count. They
  do not contain destinations, headers, or paths.
- State files live under `LOCALAPPDATA`, or `TEMP` if that is unset:
  `win-forward-proxy-exit.log`, `win-forward-proxy-health.json`,
  `win-forward-proxy-recover.json`.
- An upstream network failure is not treated as a dead proxy. Only a refused
  local port, with no matching process and a Ready task, can start anything.
- This folder does not register a scheduled task and does not replace a proxy
  that is already running.
