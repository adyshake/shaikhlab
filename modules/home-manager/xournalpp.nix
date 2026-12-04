{pkgs, ...}: let
  # nixpkgs' GTK build crashes on macOS (SVG icons never load), and Homebrew
  # dropped the cask for an invalid Gatekeeper signature. Install the official
  # app and replace that signature so Finder can open it.
  xournalpp = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "xournalpp";
    version = "1.3.7";

    src = pkgs.fetchurl {
      url = "https://github.com/xournalpp/xournalpp/releases/download/v${finalAttrs.version}/xournalpp-${finalAttrs.version}-macOS-ARM64.dmg";
      hash = "sha256-sT5SKeET2mMJRoJt3DfiXTPST+EZKrDTMnRo4xnM9NQ=";
    };

    nativeBuildInputs = [pkgs.undmg];
    sourceRoot = "Xournal++.app";

    installPhase = ''
      runHook preInstall
      mkdir -p $out/Applications/Xournal++.app
      cp -R . $out/Applications/Xournal++.app
      /usr/bin/xattr -cr $out/Applications/Xournal++.app
      /usr/bin/codesign --force --deep --sign - $out/Applications/Xournal++.app
      runHook postInstall
    '';

    meta.platforms = ["aarch64-darwin"];
  });
in {
  home.packages = [
    (pkgs.writeShellScriptBin "xournalpp" ''
      exec ${xournalpp}/Applications/Xournal++.app/Contents/MacOS/xournalpp "$@"
    '')
  ];

  home.file."Applications/Xournal++.app".source = "${xournalpp}/Applications/Xournal++.app";
}
