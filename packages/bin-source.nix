# Resolve one packages/bins.json entry to the version and fetchurl source for
# the current system. The derivation inputs are the version string and the
# per-system url/hash; the rest of the entry is updater/Renovate metadata.
{
  lib,
  fetchurl,
  stdenvNoCC,
}:
name:
let
  bins = builtins.fromJSON (builtins.readFile ./bins.json);
  spec = bins.${name} or (throw "packages/bins.json has no entry for ${name}");
  system = stdenvNoCC.hostPlatform.system;
  # One listed system keeps the historical expression, which fetched that
  # artifact on every eval system. Multiple systems select by hostPlatform.
  srcSpec =
    spec.systems.${system} or (
      if builtins.length (builtins.attrNames spec.systems) == 1 then
        builtins.head (builtins.attrValues spec.systems)
      else
        throw "${name} has no source for ${system}"
    );
  version =
    if builtins.isString spec.version then spec.version else throw "${name}: version must be a string";
  url =
    if lib.hasInfix version srcSpec.url then
      srcSpec.url
    else
      throw "${name}: url for ${system} does not contain version ${version}";
  hash =
    if builtins.isString srcSpec.hash then
      srcSpec.hash
    else
      throw "${name}: hash for ${system} must be a string";
in
{
  inherit version;
  platforms = builtins.attrNames spec.systems;
  src = fetchurl { inherit url hash; };
}
