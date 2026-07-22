{
  defaultUserRuntimeRoot =
    hostPlatform:
    if hostPlatform.isDarwin then
      "/private/var/run/nix-supervise/users"
    else
      "/run/nix-supervise/users";
}
