{
  description = "dev-shell that wraps current shell";

  outputs = { self }: {
    mkShell = { pkgs, deps, env ? {} }: let
      version = self.shortRev or "dirty";

      pkgConfigPath = pkgs.lib.concatStringsSep ":" (
        pkgs.lib.concatMap (p: [
          "${p}/lib/pkgconfig"
          "${p}/share/pkgconfig"
        ]) deps);

      extraEnvExports = pkgs.lib.concatStringsSep "\n" (
        pkgs.lib.mapAttrsToList (name: value: "export ${name}=\"${value}\"") env
      );

      text = /* bash */ ''
        #!/usr/bin/env bash

        # dev-shell-version: ${version}

        # base shell path
        shell=""
        if [ -n "''${NIX_DEVSHELL_USER_SHELL:-}" ];
          then shell=''$NIX_DEVSHELL_USER_SHELL
          else shell=${pkgs.bash}/bin/bash 
        fi

        # env name
        if [ -n "''${1:-}" ]; then
          export NIX_DEVSHELL_ENV=''$1
        else
          export NIX_DEVSHELL_ENV=dev-shell
        fi

        # env root
        if [ -n "''${2:-}" ]; then
          export NIX_DEVSHELL_ROOT=''$2
        else
          export NIX_DEVSHELL_ROOT=/
        fi

        # drop the internal positional arguments (env name and env root)
        if [ "''$#" -gt 0 ]; then shift; fi
        if [ "''$#" -gt 0 ]; then shift; fi

        # setup env
        export PATH="${pkgs.lib.makeBinPath deps}:''$PATH"
        export LD_LIBRARY_PATH="${pkgs.lib.makeLibraryPath deps}:''${LD_LIBRARY_PATH:-}"
        export PKG_CONFIG_PATH="${pkgConfigPath}:''${PKG_CONFIG_PATH:-}"

        # custom env variables
        ${extraEnvExports}

        # start shell, or run the forwarded command
        if [ "''$#" -gt 0 ]; then
          exec "''$@"
        fi
        exec ''$shell
      '';
    in pkgs.writeShellApplication {
      name = "dev-shell";
      runtimeInputs = [ pkgs.bash ];
      inherit text;
    };
  };
}





