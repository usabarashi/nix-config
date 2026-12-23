{ writeShellScriptBin, nodejs }:

# HTTP proxy in front of llama-server. It injects the current date/time and the
# web-search system prompt per request so the Web UI never sends a stale date.
writeShellScriptBin "llama-prompt-proxy" ''
  exec ${nodejs}/bin/node ${./server.mjs} "$@"
''
