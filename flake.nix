{
  description = "Meta-flake for RogerNavelsaker Nix packages and repacks";

  nixConfig = {
    extra-substituters = [
      "https://cache.nixos.org"
      "https://nix-community.cachix.org"
      "https://rogernavelsaker.cachix.org"
      "https://nacosolutions.cachix.org"
    ];
    extra-trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "rogernavelsaker.cachix.org-1:n1DtzMNhA9Rz4Kg3xlXOi/KceULu8VrMbs9WXyMFQNQ="
      "nacosolutions.cachix.org-1:JzCiW2CLcuLXtwOVAg3SlSK/kpqWbfSFEVenyKVUlug="
    ];
  };

  inputs = {
    nixpkg-grist-cli.url = "github:RogerNavelsaker/nixpkg-grist-cli/e59299246f042256526dfc2ebe2e8e7fb9040c76";

    nixpkg-hevy-cli.url = "github:RogerNavelsaker/nixpkg-hevy-cli/bc48f7fc9bdaf04fe47aca3a943ab1c551e0c9ec";
    nixpkg-strava-cli.url = "github:RogerNavelsaker/nixpkg-strava-cli/3a76c28a1d3916464b534558d0233036f369cc94";
    nixpkg-gh-ops.url = "github:RogerNavelsaker/nixpkg-gh-ops";
    nixpkg-wt-ops.url = "github:RogerNavelsaker/nixpkg-wt-ops";
    nixpkg-orca-ops.url = "github:RogerNavelsaker/nixpkg-orca-ops";
  };


  # Output shape is unchanged: nixpkgs.<system>.<pkg>.
  #
  # Primary source: index/<system>.json (built by scripts/build-store-index.sh
  # from each nixpkg-*'s `store-index` release). Entries become fake derivations
  # whose outPaths substitute from rogernavelsaker.cachix.org; `.original` lazily
  # fetches the real flake at the recorded rev (nothing is fetched until used).
  #
  # Fallback (legacy, removed by scripts/drop-legacy-inputs.sh once every repo
  # publishes a manifest): the nixpkg-* flake inputs above, used only for
  # packages absent from the index.
  outputs = inputs@{ self, ... }:
    let
      mkFake = import ./nix/mk-fake-derivation.nix;
      legacyInputs = builtins.removeAttrs inputs [ "nixpkgs" "self" ];
      stripPrefix = name: builtins.substring 7 (builtins.stringLength name) name; # "nixpkg-"
      indexFile = system: ./index/${system}.json;
      readIndex = system:
        if builtins.pathExists (indexFile system)
        then builtins.fromJSON (builtins.readFile (indexFile system))
        else { };
      indexSystems = builtins.filter (n: n != null) (map
        (f:
          let m = builtins.match "(.*)\\.json" f; in
          if m == null then null else builtins.head m)
        (builtins.attrNames (builtins.readDir ./index)));
      systems = builtins.attrNames (builtins.listToAttrs (map (s: { name = s; value = null; }) (indexSystems ++ [ "x86_64-linux" ])));

      forSystem = system:
        let
          index = readIndex system;
          fromIndex = builtins.mapAttrs
            (name: entry: mkFake {
              path = [ "nixpkgs" system name ];
              original = (builtins.getFlake "github:${entry.repo}/${entry.rev}").packages.${system}.default;
            } entry)
            index;
          fromLegacy = builtins.listToAttrs (builtins.concatMap
            (iname:
              let flake = legacyInputs.${iname}; in
              if flake ? packages && flake.packages ? ${system}
              then [{ name = stripPrefix iname; value = flake.packages.${system}.default; }]
              else [ ])
            (builtins.attrNames legacyInputs));
        in
        fromLegacy // fromIndex;
    in {
      nixpkgs = builtins.listToAttrs (map (s: { name = s; value = forSystem s; }) systems);
      packages.x86_64-linux.gh-ops = inputs.nixpkg-gh-ops.packages.x86_64-linux.gh-ops;
      packages.x86_64-linux.wt-ops = inputs.nixpkg-wt-ops.packages.x86_64-linux.wt-ops;
      packages.x86_64-linux.orca-ops = inputs.nixpkg-orca-ops.packages.x86_64-linux.orca-ops;
      packages.x86_64-linux.grist-community-image = inputs.nixpkg-grist-cli.packages.x86_64-linux.image;
      apps.x86_64-linux.grist-cli = inputs.nixpkg-grist-cli.apps.x86_64-linux.default;
    };
}
