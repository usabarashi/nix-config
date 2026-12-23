{ writeShellScriptBin, nodejs }:

# HTTP proxy in front of llama-server that injects the current date/time and
# web-search system prompt per request.
writeShellScriptBin "llama-prompt-proxy" ''
  exec ${nodejs}/bin/node ${./server.mjs} "$@"
''
