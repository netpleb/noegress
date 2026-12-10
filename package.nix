{
  stdenvNoCC,
  pkgs,
  lib,
  makeWrapper,
}:

stdenvNoCC.mkDerivation {
  name = "noegress";
  src = ./.;

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    mkdir -p $out/bin
    cp -r noegress.sh $out/bin/noegress

    wrapProgram $out/bin/noegress \
        --prefix PATH : ${
          lib.makeBinPath [
            pkgs.bash
            pkgs.coreutils
            pkgs.gawk
            pkgs.glibc.bin
            pkgs.iproute2
            pkgs.socat
            pkgs.util-linux
          ]
        }
  '';

  meta = with lib; {
    description = "Run commands with no network egress except what you allow";
    homepage = "https://github.com/netpleb/noegress";
    license = licenses.mit;
    maintainers = with maintainers; [ netpleb ];
    mainProgram = "noegress";
    platforms = platforms.linux;
  };
}
