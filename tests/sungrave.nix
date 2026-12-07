# nix eval --impure --json --expr 'let f = builtins.getFlake ("path:" + toString ./.); in import ./tests/sungrave.nix { inherit (f.darwinConfigurations) luna sungrave; }'
{ luna, sungrave }:
let
  lib = sungrave.pkgs.lib;
  sc = sungrave.config;
  lc = luna.config;
  agent = sc.launchd.user.agents.apple-pim-mcp;
  agentCfg = agent.serviceConfig;
  tsDaemon = sc.launchd.daemons.tailnet-services;
  tsPublish = sc.launchd.daemons.tailnet-services-publish;
  sysPkgNames = map (p: p.pname or p.name or "") sc.environment.systemPackages;
  pimCfg = builtins.fromJSON sc.home-manager.users.ncwade.home.file.".config/apple-pim/config.json".text;
in
assert sc.launchd.user.agents ? apple-pim-mcp;
assert !(sc.launchd.user.agents ? icloud-mcp);
assert sc.launchd.daemons ? tailnet-services;
assert sc.launchd.daemons ? tailnet-services-publish;
assert !(lc.launchd.user.agents ? apple-pim-mcp);
assert !(lc.launchd.user.agents ? icloud-mcp);
assert !(lc.launchd.daemons ? tailnet-services);
assert !(lc.launchd.daemons ? tailnet-services-publish);
assert pimCfg.mail.enabled == true;
assert pimCfg.calendars.enabled == false;
assert pimCfg.reminders.enabled == false;
assert pimCfg.contacts.enabled == false;
assert lib.hasInfix "--host 127.0.0.1 --port 8788 --pass-environment" agent.command;
assert agentCfg.EnvironmentVariables.APPLE_PIM_HELPER_APP == "/Users/ncwade/Applications/Apple PIM Helper.app";
assert agentCfg.RunAtLoad == true;
assert agentCfg.KeepAlive == true;
assert agentCfg.StandardOutPath == "/Users/ncwade/Library/Logs/apple-pim-mcp.log";
assert agentCfg.StandardErrorPath == "/Users/ncwade/Library/Logs/apple-pim-mcp.log";
assert lib.hasInfix "--service=svc:pim --https=443 --yes http://127.0.0.1:8788" tsPublish.script;
assert lib.hasInfix "tag:sungrave-services" tsPublish.script;
assert tsDaemon.serviceConfig.RunAtLoad == true;
assert tsDaemon.serviceConfig.KeepAlive == true;
assert tsPublish.serviceConfig.RunAtLoad == true;
assert tsPublish.serviceConfig.KeepAlive.SuccessfulExit == false;
assert !(builtins.elem "tailscale" sysPkgNames);
assert builtins.elem "tailnet-services-ctl" sysPkgNames;
{
  sungrave = sc.system.build.toplevel.drvPath;
  luna = lc.system.build.toplevel.drvPath;
}
