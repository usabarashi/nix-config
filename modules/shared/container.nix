{ config, pkgs, ... }:
{
  home.packages = with pkgs; [
    colima
    docker
  ];

  # see: https://docs.docker.jp/compose/install/compose-plugin.html#compose-install-the-plugin-manually
  home.activation.dockerComposeConfig = config.lib.dag.entryAfter [ "writeBoundary" ] ''
    echo "Setting Docker Compose Plugin configuration..."
    mkdir -p ${config.home.homeDirectory}/.docker/cli-plugins
    rm -f ${config.home.homeDirectory}/.docker/cli-plugins/docker-compose
    ln -s ${pkgs.customPackages.docker-compose}/cli-plugins/docker-compose ${config.home.homeDirectory}/.docker/cli-plugins/docker-compose
  '';
}
