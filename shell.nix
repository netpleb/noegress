{ pkgs }:
pkgs.mkShell {
  buildInputs = [
    pkgs.socat

    (pkgs.callPackage ./package.nix { })

    (pkgs.writeShellScriptBin "format" ''
      set -xe
      ${pkgs.nixfmt}/bin/nixfmt *.nix
      ${pkgs.shfmt}/bin/shfmt --indent 2 --write *.sh
    '')
  ];

  shellHook = ''
    ${pkgs.figlet}/bin/figlet "noegress"
  '';
}
