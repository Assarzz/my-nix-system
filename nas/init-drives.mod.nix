# Depends on the ID_WWN of the hard drives used.
{
  insomniac.modules = [
    ({pkgs, lib, ...}:{
      services.udev.extraRules =
        let
          mkRule = as: lib.concatStringsSep ", " as;
          mkRules = rs: lib.concatStringsSep "\n" rs;
        in
        mkRules ([

          # nas
          (mkRule [
            ''ACTION=="add|change"''
            ''ENV{ID_WWN}=="0x5000039dc8cb3799"''
            ''RUN+="${pkgs.hdparm}/bin/hdparm -B 90 $devnode"''
          ])
          # backup (only on initial add, and standby -y rather than hard sleep -Y which forces a SATA reset on wake)
          (mkRule [
            ''ACTION=="add"''
            ''ENV{ID_WWN}=="0x5000039dc8cb1e82"''
            ''RUN+="${pkgs.hdparm}/bin/hdparm -y $devnode"''
          ])
        ]);
    })
  ];
}


