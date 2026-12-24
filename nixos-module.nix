{ config, lib, pkgs, ... }:

let
  cfg = config.services.budget-backend;
  inherit (lib) mkEnableOption mkOption types;
  credential = name: file: "${name}:${file}";
  credentials =
    lib.optional (cfg.walletConfigFile != null)
      (credential "wallet_config" cfg.walletConfigFile)
    ++ lib.optional (cfg.zerionApiKeyFile != null)
      (credential "zerion_api_key" cfg.zerionApiKeyFile)
    ++ lib.optional (cfg.taostatsApiKeyFile != null)
      (credential "taostats_api_key" cfg.taostatsApiKeyFile)
    ++ lib.optional (cfg.bitcoindPasswordFile != null)
      (credential "bitcoind_rpc_password" cfg.bitcoindPasswordFile);
  bitcoindEnv =
    lib.optional (cfg.bitcoindUrl != null) "BITCOIND_RPC_URL=${cfg.bitcoindUrl}"
    ++ lib.optional (cfg.bitcoindUser != null) "BITCOIND_RPC_USER=${cfg.bitcoindUser}";
in
{
  options.services.budget-backend = {
    enable = mkEnableOption "Budget Backend Service";

    package = mkOption {
      type = types.package;
      description = "The budget backend package to use.";
      default = pkgs.ocamlPackages.callPackage ./default.nix {};
    };

    port = mkOption {
      type = types.port;
      default = 5000;
      description = "Port to listen on.";
    };

    webhookUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Optional public HTTPS URL Plaid should POST webhooks to.";
    };

    secretsFile = mkOption {
      type = types.path;
      default = ./secrets.yaml;
      description = "Path to the sops encrypted secrets file.";
    };

    walletConfigFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Path to a wallet-watcher config.json, usually a sops secret under
        /run/secrets. A string so the file is not copied into the Nix store.
        When null, crypto sync stays off.
      '';
    };

    zerionApiKeyFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Path to a file holding ZERION_API_KEY. Enables EVM tokens and DeFi positions.";
    };

    taostatsApiKeyFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Path to a file holding TAOSTATS_API_KEY. Required for Bittensor balances.";
    };

    bitcoindUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "bitcoind RPC URL for bitcoin descriptors.";
    };

    bitcoindUser = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "bitcoind RPC user for bitcoin descriptors.";
    };

    bitcoindPasswordFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Path to a file holding BITCOIND_RPC_PASSWORD.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Define sops secrets
    sops.secrets.PLAID_CLIENT_ID = {
      sopsFile = cfg.secretsFile;
      format = "yaml";
    };
    sops.secrets.PLAID_SECRET = {
      sopsFile = cfg.secretsFile;
      format = "yaml";
    };

    # Create an environment file template
    sops.templates."budget-backend.env".content = ''
      PLAID_CLIENT_ID=${config.sops.placeholder.PLAID_CLIENT_ID}
      PLAID_SECRET=${config.sops.placeholder.PLAID_SECRET}
      PORT=${toString cfg.port}
      ${lib.optionalString (cfg.webhookUrl != null) "PLAID_WEBHOOK_URL=${cfg.webhookUrl}"}
    '';

    networking.firewall.allowedTCPPorts = [ cfg.port ];

    # Create a system user for the service
    users.users.budget-backend = {
      isSystemUser = true;
      group = "budget-backend";
      description = "Budget Backend Service User";
    };
    users.groups.budget-backend = {};

    systemd.services.budget-backend = {
      description = "Budget Backend Service";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      
      serviceConfig = {
        ExecStart = "${pkgs.writeShellScript "budget-backend" ''
          ${lib.optionalString (cfg.walletConfigFile != null) ''
            export WALLET_CONFIG="$CREDENTIALS_DIRECTORY/wallet_config"
          ''}
          ${lib.optionalString (cfg.zerionApiKeyFile != null) ''
            export ZERION_API_KEY="$(<"$CREDENTIALS_DIRECTORY/zerion_api_key")"
          ''}
          ${lib.optionalString (cfg.taostatsApiKeyFile != null) ''
            export TAOSTATS_API_KEY="$(<"$CREDENTIALS_DIRECTORY/taostats_api_key")"
          ''}
          ${lib.optionalString (cfg.bitcoindPasswordFile != null) ''
            export BITCOIND_RPC_PASSWORD="$(<"$CREDENTIALS_DIRECTORY/bitcoind_rpc_password")"
          ''}
          exec ${cfg.package}/bin/main.exe
        ''}";
        User = "budget-backend";
        Group = "budget-backend";
        Restart = "always";
        
        # Load environment variables from the generated template file
        EnvironmentFile = config.sops.templates."budget-backend.env".path;
        
        # Security hardening
        DynamicUser = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
      } // lib.optionalAttrs (credentials != []) {
        LoadCredential = credentials;
      } // lib.optionalAttrs (bitcoindEnv != []) {
        Environment = bitcoindEnv;
      };
    };
  };
}
