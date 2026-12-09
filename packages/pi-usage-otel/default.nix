# node_modules for config/pi/extensions/usage-otel, which is read-only in the
# sandbox. index.ts and usage.ts are copied so free-tier can use `pi -e`.
{
  buildNpmPackage,
}:
buildNpmPackage {
  pname = "pi-usage-otel";
  version = "0.1.0";

  src = builtins.path {
    name = "pi-usage-otel-src";
    path = ../../config/pi/extensions/usage-otel;
  };

  # Regenerate when package-lock.json changes; Renovate does not:
  #   prefetch-npm-deps config/pi/extensions/usage-otel/package-lock.json
  npmDepsHash = "sha256-1OEajOyD2SEAscCWx6W+ztlKxw/shzCAcmSsjp9JJ/4=";
  npmFlags = [ "--omit=dev" ];
  dontNpmBuild = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp package.json index.ts usage.ts "$out/"
    cp -R node_modules "$out/node_modules"
    runHook postInstall
  '';

  meta.description = "OpenTelemetry SDK node_modules for the Pi usage extension";
}
