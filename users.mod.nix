{
  universal.modules = [
    {

      users.mutableUsers = true; # Not planning on mutating users, but being able to accidentaly change my password seems scary
      users.users.assar = {
        isNormalUser = true;
        home = "/home/assar";
        description = "Assar Lannerborn";
        group = "assar"; # instead of users, assar will be the primary group as is common on other distros
        extraGroups = [
          "wheel"
          "networkmanager"
          "plugdev"
        ];
        hashedPassword = "$y$j9T$mxvQmMdU/WfPfvnh4f1xk1$g0on.Tq4lJWy43YN9ok/GQ6bufbeG45NCax3HrI1sa6";
        openssh.authorizedKeys.keys = [ "ssh-dss AAAAB3Nza... assar@foobar" ]; # dont know what this does. TODO test removing it.
      };
      users.groups."assar" = {};
      users.users.root = {
        hashedPassword = "$y$j9T$mxvQmMdU/WfPfvnh4f1xk1$g0on.Tq4lJWy43YN9ok/GQ6bufbeG45NCax3HrI1sa6";
      };
    }
  ];

    insomniac.modules = [
    {
      # sudo commands don't require password, so my beutiful agents can run things yolo mode.
      security.sudo.wheelNeedsPassword = false;
    }
  ];

}
