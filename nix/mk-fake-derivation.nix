# Turns a store-index manifest entry into a fake derivation whose outPaths are
# substitutable from the binary cache. Pattern from tomberek/fastpkgs.
#
#   mkFakeDerivation { path = [ "nixpkgs" system name ]; original = <lazy>; } entry
#
# `original` is a thunk (never forced here) for the real package, normally
# builtins.getFlake of the repo at the recorded rev.
{ path, original }:
entry:
let
  outputs = entry.outputs or (throw "store-index entry ${entry.name or "?"}: no outputs");
  outputNames = builtins.attrNames outputs;
  defaultOutput =
    if outputs ? bin then
      "bin"
    else if outputs ? out then
      "out"
    else if outputs ? lib then
      "lib"
    else
      builtins.head outputNames;
  storePath = p: builtins.appendContext p { ${p} = { path = true; }; };
  outputsSet = builtins.mapAttrs (_: storePath) outputs;
  outputsList = map (name: {
    inherit name;
    value = outputsSet.${name};
  }) outputNames;
  meta = (entry.meta or { }) // { };
in
{
  name = "${entry.pname or entry.name}-${entry.version or "unknown"}";
  pname = entry.pname or entry.name;
  version = entry.version or null;
  system = entry.system;
  inherit meta original;
  drvPath = throw ''
    ${builtins.concatStringsSep "." path} is a fake derivation from the store index.
    Use ${builtins.concatStringsSep "." path}.out (or one of: ${builtins.concatStringsSep ", " outputNames}),
    or ${builtins.concatStringsSep "." path}.original for the real derivation.
  '';
  outPath = outputsSet.${defaultOutput};
}
// outputsSet
// {
  type = "derivation";
  outputs = outputNames;
  all = outputsList;
}
