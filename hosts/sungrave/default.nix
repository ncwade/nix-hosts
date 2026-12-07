{ ... }:
{
  imports = [
    ../../modules/darwin/tailnet-services
    ../../modules/darwin/apple-pim
  ];

  personal.tailnetServices = {
    enable = true;
    hostName = "sungrave-services";
    tag = "tag:sungrave-services";
  };

  personal.applePim = {
    enable = true;
    port = 8788;
    serviceName = "pim";
    tailnetDomain = "tailf3d82.ts.net";
  };
}
