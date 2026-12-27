{
  writeShellScriptBin,
  nodejs,
}:

# No dependencies beyond Node's builtins, so there is nothing to vendor and no
# npm lock to keep in step.
writeShellScriptBin "web-search-mcp" ''
  exec ${nodejs}/bin/node ${./server.mjs} "$@"
''
