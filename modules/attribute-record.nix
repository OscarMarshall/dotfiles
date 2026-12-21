# `attributeRecord`: a Den attribute type (den.attributes.<name>.type) for a record whose readers
# test optional fields with `?` / `or`. A plain `lib.types.submodule` would give every declared
# option a value (or a throw), so `vh ? port` would always be true. Here only `options` - fields
# with a checked type, and a default where readers already assume one - always appear; the
# `optional` fields pass through unchanged (`lib.types.raw`: functions, paths and derivations
# included) and stay absent when unset. Any other field name fails in the aspect that emitted it,
# so a misspelt field can't silently fall back to a reader's default.
{ lib, ... }: {
  _module.args.attributeRecord =
    {
      options,
      name,
      optional,
    }:
    let
      known = lib.attrNames options ++ optional;
      unknownIn = v: lib.subtractLists known (lib.attrNames v);
    in
    lib.types.addCheck
      (lib.types.submodule {
        inherit options;
        freeformType = lib.types.attrsOf lib.types.raw;
      })
      (
        v:
        !(lib.isAttrs v)
        || v ? _type
        || unknownIn v == [ ]
        || throw "den.attributes.${name}: unknown field(s) ${
          lib.concatMapStringsSep ", " (f: "`${f}`") (unknownIn v)
        } - see the record shape documented with its declaration"
      );
}
