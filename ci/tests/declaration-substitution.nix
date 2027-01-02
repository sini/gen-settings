# T2 declaration-substitution (L3). Fold-then-substitute equals folding pre-substituted inputs, because
# refs are merge-atomic (§2.2). Refs in defaults, in layer values, deep inside values, as list
# elements under `append`, at sub-keys under `recursive` (shadowed and surviving). Merge-atomicity:
# a ref shadowed by a later `replace` layer is never *followed* (sentinel resolveRef, never called).
{
  lib,
  genSettings,
  genAlgebra,
  ...
}:
let
  inherit (genSettings)
    mkSchema
    resolveOne
    mkDeclaration
    ;
  fx = import ./_fixtures/fixtures.nix { inherit lib; };
  foldLayers = genAlgebra.record.foldLayers;

  theme = fx.aspects.theme;
  # A concrete resolver mapping any ref to a marker of its path (so equivalence is checkable).
  resolveRef = { aspect, path }: "R:${lib.concatStringsSep "." path}";

  # A resolver that MUST NOT be called (proves a shadowed/absent ref is never followed).
  sentinelRef = { aspect, path }: throw "resolveRef called — should not happen";

  # ── ref in a default, no overriding layer ──
  schemaDefaultRef = mkSchema fx.aspects.terminal {
    font = {
      default = mkDeclaration theme [
        "font"
        "mono"
      ];
    };
  };
  resDefaultRef = resolveOne { inherit resolveRef; } schemaDefaultRef [ ];

  # ── ref in a layer value, deep + list element under append ──
  schemaDeep = mkSchema fx.aspects.terminal {
    cfg = {
      default = {
        k = "base";
      };
    };
    ports = {
      default = [ ];
      merge = "append";
    };
  };
  resDeep = resolveOne { inherit resolveRef; } schemaDeep [
    (fx.mkLayer {
      value = {
        cfg = {
          k = mkDeclaration theme [ "font" ];
        }; # deep inside an attrset value
        ports = [
          (mkDeclaration theme [ "p1" ])
          7
        ]; # ref as a list element
      };
    })
  ];
  # The same fold with refs pre-substituted — L3 equivalence target.
  resDeepPre = foldLayers {
    inherit (schemaDeep) strategies defaults;
    layers = [
      {
        cfg = {
          k = "R:font";
        };
        ports = [
          "R:p1"
          7
        ];
      }
    ];
  };

  # ── shadowed ref under replace: the default ref is beaten by a concrete layer ──
  schemaShadow = mkSchema fx.aspects.terminal {
    font = {
      default = mkDeclaration fx.aspects.absent [ "gone" ];
    };
  };
  resShadow =
    resolveOne
      {
        resolveRef = sentinelRef; # never called: the winning value carries no ref
      }
      schemaShadow
      [
        (fx.mkLayer {
          rendered = "host";
          value = {
            font = "concrete";
          };
        })
      ];

  # ── surviving ref under recursive at a sub-key ──
  schemaRec = mkSchema fx.aspects.terminal {
    opts = {
      default = {
        a = 1;
      };
      merge = "recursive";
    };
  };
  resRec = resolveOne { inherit resolveRef; } schemaRec [
    (fx.mkLayer {
      value = {
        opts = {
          b = mkDeclaration theme [ "x" ];
        };
      };
    })
  ];

  # ── a ref as a WHOLE contribution to a recursive field ──
  # `opts` of terminal over the target `{ b = 2; path = "p"; }`: `path` is also a key of the ref's own record.
  target = {
    b = 2;
    path = "p";
  };
  whole = mkDeclaration theme [ "opts" ];
  recField =
    aspect: default:
    mkSchema aspect {
      opts = {
        inherit default;
        merge = "recursive";
      };
    };
  layersOf = map (
    opts:
    fx.mkLayer {
      value = { inherit opts; };
    }
  );
  themeMember = {
    schema = mkSchema theme { opts.default = target; };
    layers = [ ];
  };
  # The field through both resolvers, beside gen-algebra's fold of the same contributions with each
  # whole ref replaced by its target.
  wholeRef =
    default: contributions:
    let
      schema = recField fx.aspects.terminal default;
      layers = layersOf contributions;
      known = c: if genSettings.isFieldDeclaration c then target else c;
    in
    {
      one = (resolveOne { resolveRef = _: target; } schema layers).value.opts;
      all =
        (genSettings.resolveAll [
          { inherit schema layers; }
          themeMember
        ]).value.terminal.opts;
      presubstituted =
        (foldLayers {
          inherit (schema) strategies;
          defaults.opts = known default;
          layers = map (c: { opts = known c; }) contributions;
        }).opts;
    };
  agreeOn = v: {
    one = v;
    all = v;
    presubstituted = v;
  };
  resolvesTo =
    value: default: contributions:
    builtins.tryEval (
      builtins.deepSeq
        (resolveOne { resolveRef = _: value; } (recField fx.aspects.terminal default) (
          layersOf contributions
        )).value.opts
        true
    );
in
{
  flake.tests.declaration-substitution = {
    # RED (the raw fold, substituted afterwards): `target` alone, `a` and `c` lost.
    test-recursive-whole-ref-in-a-layer-keeps-the-other-keys = {
      expr = wholeRef { a = 1; } [
        whole
        { c = 3; }
      ];
      expected = agreeOn {
        a = 1;
        b = 2;
        c = 3;
        path = "p";
      };
    };
    # RED: the more specific layer loses to the referenced default.
    test-recursive-whole-ref-default-yields-to-a-later-layer = {
      expr = wholeRef whole [ { b = 9; } ];
      expected = agreeOn {
        b = 9;
        path = "p";
      };
    };
    # RED: a later key `path` lands in the ref's own record and redirects it.
    test-recursive-later-key-never-redirects-a-whole-ref = {
      expr = wholeRef whole [ { path = [ "other" ]; } ];
      expected = agreeOn {
        b = 2;
        path = [ "other" ];
      };
    };
    # Refs at sub-keys beside a whole ref, one shadowed: only the survivor is followed.
    test-recursive-subkey-refs-beside-a-whole-ref = {
      expr =
        (resolveOne
          {
            resolveRef =
              { path, ... }:
              if path == [ "opts" ] then
                target
              else if path == [ "gone" ] then
                sentinelRef {
                  aspect = theme;
                  inherit path;
                }
              else
                "R:${lib.concatStringsSep "." path}";
          }
          (recField fx.aspects.terminal { a = mkDeclaration theme [ "gone" ]; })
          (layersOf [
            whole
            {
              a = 1;
              d = mkDeclaration theme [ "x" ];
            }
          ])
        ).value.opts;
      expected = target // {
        a = 1;
        d = "R:x";
      };
    };
    # The resolved value is final: data a resolver hands back is not substituted again, here a function,
    # which substitution refuses.
    test-recursive-whole-ref-value-is-not-substituted-again = {
      expr = (
        (resolveOne { resolveRef = _: { f = x: x + 1; }; } (recField fx.aspects.terminal {
          a = 1;
        }) (layersOf [ whole ])).value.opts.f
          1
      );
      expected = 2;
    };
    # Provenance reads the contributions as written: one entry each, the ref's own with its hop.
    test-recursive-whole-ref-provenance = {
      expr =
        map
          (e: {
            inherit (e) value;
            hops = map (r: r.path) e.refs;
          })
          (resolveOne { resolveRef = _: target; } (recField fx.aspects.terminal { a = 1; }) (layersOf [
            whole
            { c = 3; }
          ])).provenance.opts;
      expected = [
        {
          value.a = 1;
          hops = [ ];
        }
        {
          value = target;
          hops = [ [ "opts" ] ];
        }
        {
          value.c = 3;
          hops = [ ];
        }
      ];
    };
    # A target that is no attribute set cannot fold; a default no layer contributes to is not folded.
    test-recursive-whole-ref-to-a-non-set = {
      expr = {
        folded = (resolvesTo "mono" { a = 1; } [ whole ]).success;
        unfolded =
          (resolveOne { resolveRef = _: "mono"; } (recField fx.aspects.terminal whole) [ ]).value.opts;
      };
      expected = {
        folded = false;
        unfolded = "mono";
      };
    };
    # ref in a default resolves during the fold.
    test-default-ref-resolves = {
      expr = resDefaultRef.value.font;
      expected = "R:font.mono";
    };
    # deep + list-element refs resolve, and equal the pre-substituted fold (L3).
    test-deep-and-list-equiv = {
      expr = resDeep.value;
      expected = resDeepPre;
    };
    test-list-ref-element = {
      expr = resDeep.value.ports;
      expected = [
        "R:p1"
        7
      ];
    };
    # merge-atomicity: a shadowed ref is never followed — sentinel resolver stays uncalled.
    test-shadowed-ref-not-followed = {
      expr = resShadow.value.font;
      expected = "concrete";
    };

    # ── den-hoag-v81qx: whole reference in an `append` field ──
    test-append-whole-ref-list-and-ordering = {
      expr =
        let
          s = mkSchema fx.aspects.terminal {
            ports = {
              default = [ 0 ];
              merge = "append";
            };
          };
          ls = [
            {
              scope = { };
              rendered = "l1";
              via = null;
              value = {
                ports = [ 1 ];
              };
            }
            {
              scope = { };
              rendered = "l2";
              via = null;
              value = {
                ports = whole;
              };
            }
            {
              scope = { };
              rendered = "l3";
              via = null;
              value = {
                ports = [ 3 ];
              };
            }
          ];
          res = resolveOne { resolveRef = _: [ 2 ]; } s ls;
        in
        {
          value = res.value.ports;
          provHops = map (e: map (r: r.path) e.refs) res.provenance.ports;
        };
      expected = {
        value = [
          0
          1
          2
          3
        ];
        provHops = [
          [ ]
          [ ]
          [ [ "opts" ] ]
          [ ]
        ];
      };
    };

    test-append-whole-ref-invalid-target-named-refusal = {
      expr =
        let
          s = mkSchema fx.aspects.terminal {
            ports = {
              default = [ 1 ];
              merge = "append";
            };
          };
          ls = [
            {
              scope = { };
              rendered = "l1";
              via = null;
              value = {
                ports = whole;
              };
            }
          ];
          tryWith =
            targetVal:
            builtins.tryEval (
              builtins.deepSeq (resolveOne { resolveRef = _: targetVal; } s ls).value.ports true
            );
        in
        {
          intTarget = (tryWith 42).success;
          setTarget = (tryWith { a = 1; }).success;
          refTarget = (tryWith whole).success;
          unfoldedDefault =
            (resolveOne { resolveRef = _: 42; } (mkSchema fx.aspects.terminal {
              ports = {
                default = whole;
                merge = "append";
              };
            }) [ ]).value.ports;
        };
      expected = {
        intTarget = false;
        setTarget = false;
        refTarget = false;
        unfoldedDefault = 42;
      };
    };

    test-append-whole-ref-lazy-unread-and-nested-controls = {
      expr =
        let
          s = mkSchema fx.aspects.terminal {
            ok = {
              default = [ "a" ];
              merge = "append";
            };
            unreadBad = {
              default = [ 1 ];
              merge = "append";
            };
          };
          resLazy = resolveOne { resolveRef = _: builtins.abort "must-not-force-unread"; } s [
            {
              scope = { };
              rendered = "l1";
              via = null;
              value = {
                ok = [ "b" ];
                unreadBad = whole;
              };
            }
          ];
          # Nested element ref alongside whole ref, plus resolveAll transitive append chain
          elemRef = mkDeclaration fx.aspects.theme [ "p" ];
          resNested =
            resolveOne
              {
                resolveRef =
                  { path, ... }:
                  if path == [ "opts" ] then [ 2 ] else 99;
              }
              (mkSchema fx.aspects.terminal {
                ports = {
                  default = whole;
                  merge = "append";
                };
              })
              [
                {
                  scope = { };
                  rendered = "l1";
                  via = null;
                  value = {
                    ports = [
                      1
                      elemRef
                    ];
                  };
                }
              ];
          all = genSettings.resolveAll [
            {
              schema = mkSchema fx.aspects.theme {
                p = {
                  default = [ 10 ];
                  merge = "append";
                };
              };
              layers = [ ];
            }
            {
              schema = mkSchema fx.aspects.terminal {
                ports = {
                  default = [ 0 ];
                  merge = "append";
                };
              };
              layers = [
                {
                  scope = { };
                  rendered = "l1";
                  via = null;
                  value = {
                    ports = mkDeclaration fx.aspects.theme [ "p" ];
                  };
                }
              ];
            }
          ];
        in
        {
          lazyOk = resLazy.value.ok;
          nested = resNested.value.ports;
          resolveAllAppend = all.value.${fx.aspects.terminal.name}.ports;
        };
      expected = {
        lazyOk = [
          "a"
          "b"
        ];
        nested = [
          2
          1
          99
        ];
        resolveAllAppend = [
          0
          10
        ];
      };
    };
    # a ref surviving under recursive at a sub-key is resolved as a unit.
    test-recursive-subkey-ref = {
      expr = resRec.value.opts;
      expected = {
        a = 1;
        b = "R:x";
      };
    };
  };
}
