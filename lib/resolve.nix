# resolveOne / resolveAll — the stratified fold plus fold-then-substitute ref resolution.
#
# The fold itself lives in gen-algebra (`record.foldLayersTraced`, the single fold implementation
# per Spike 5 — never reimplemented here). Authority is positional: for `replace`, the last
# contributor wins; `append`/`recursive` accumulate in layer order. The deliberate absence of a
# per-declaration strength dimension (the CSS Cascading & Inheritance L5 §6 / nixpkgs mkOverride
# lattice) is the honest realization of authority-by-position (config/policy precedence research).
{
  prelude,
  algebra,
  declaration,
  graph,
  display,
}:
let
  inherit (builtins)
    attrNames
    listToAttrs
    concatStringsSep
    elem
    filter
    length
    map
    mapAttrs
    foldl'
    isAttrs
    isList
    isFunction
    typeOf
    head
    seq
    ;
  inherit (declaration) isFieldDeclaration fieldDeclarationsIn;
  inherit (display) renderAt shortHash;
  inherit (graph) refGraph assertAcyclic;

  # The ground types of Nix's value language: the leaves substitution returns untouched. `set` and
  # `list` are the composites it descends, and a ref is the one leaf it replaces — so naming these
  # six is what lets the dispatch below enumerate its cases instead of ending in a fall-through.
  #
  # A membership SET rather than a list, because this is tested at every leaf of every substituted
  # value. `builtins.elem` over the same six names walks a list per leaf and measured materially
  # more expensive on a substitution-heavy workload; this test measured at +1.1% thunks against the
  # partial dispatch it replaces, with counters BYTE-IDENTICAL to an `else v` control performing no
  # leaf test at all. Totality is free; the list was what was not. The multiple for the rejected
  # form is workload- and build-dependent — hoisting alone moves it — so it is not pinned here.
  leafTypes = {
    int = true;
    float = true;
    bool = true;
    string = true;
    path = true;
    "null" = true;
  };

  # Deep ref substitution. Refs are merge-atomic (§2.2): a ref is replaced wholesale, never
  # merged into — so fold-then-substitute equals folding pre-substituted inputs (L3). The refs
  # that are no unit of their raw fold are whole contributions to a `recursive` or `append`
  # field, whose units are the keys or elements of the value it stands for: `foldResolved` takes them.
  #
  # ★ THE DISPATCH IS TOTAL, AND IT REFUSES WHAT THE SCAN REFUSES. `fieldDeclarationsIn` derives the dependency
  #   graph and its domain is data: a function in a scanned position is refused there, never
  #   skipped as a leaf. This produces the value. Were substitution to admit an input the scan
  #   refuses, a value would be produced from an input no edge was ever derived over — and the
  #   static/applicative discipline `graph.nix` cites (Mokhov, Mitchell & Peyton Jones, ICFP 2018,
  #   §3) is precisely the requirement that the extracted dependencies and the produced value range
  #   over the same inputs. So the residual case throws rather than falling through, and it throws
  #   HERE: this is the single substitution primitive both `resolveOne` and `resolveAll` reach a
  #   resolved value through, so refusing at this point removes the case instead of catching it at
  #   one of them and leaving the other open.
  #
  #   Two arms reach the same refusal, and they are not redundant. `isFunction` is the case that
  #   exists — the one the scan refuses and the one a consumer can write. The membership test after
  #   it is what makes the dispatch total: every value the language does not offer as a leaf is
  #   refused, and `lambda` is merely its only inhabitant today. The message names the type it was
  #   handed rather than saying "function", so the second arm is not a message written for a value
  #   nobody can construct.
  #
  # ★ THE MESSAGE CARRIES NO E-CODE, DELIBERATELY. Whether a refusal about the ref datum — whose
  #   machinery lives in the library that owns that datum — speaks in this library's E-vocabulary
  #   is an open question this text is written not to prejudge. What it does assert is the
  #   POSITION: the field-headed address of the value that carried the offending input. Settling
  #   the vocabulary changes the prefix and nothing else here.
  #
  # ★ THE POSITION IS THE FIELD, AND IS FIXED FOR THE DESCENT. It is not extended with each attr
  #   name and list index walked into, because that subpath is neither free nor missing. Not free:
  #   accumulating one allocates a record at every node of every conforming value, and measured as
  #   the dominant cost of this whole change — paid forever, to sharpen a message that conforming
  #   input never produces. Not missing: the scan refuses the same value and its refusal carries its
  #   own subpath, so on `{ colors = [ "ok" (_: someRef) ]; }` the pair reports `aspect(theme#…).f`
  #   here and `colors.1` there. The field is also the coordinate E2, E4 and E5 already blame.
  refuse =
    at: v:
    throw "gen-settings: cannot substitute into a value of type '${typeOf v}': ${renderAt at} — substitution ranges over the same data the ref scan derives the dependency graph from, and that scan refuses this position rather than treating it as a leaf, so a value produced here would come from an input no dependency edge was ever derived over";

  substDeep =
    resolve: at: v:
    if isFieldDeclaration v then
      resolve { inherit (v) aspect path; }
    else if isAttrs v then
      mapAttrs (_: e: substDeep resolve at e) v
    else if isList v then
      map (substDeep resolve at) v
    else if isFunction v then
      refuse at v
    else if leafTypes ? ${typeOf v} then
      v
    else
      refuse at v;

  # Structured layer label — fully opaque to foldLayersTraced (it stores labels into provenance
  # and never reads them; the value fold is independent of them, L4).
  layerLabel = l: { inherit (l) scope rendered via; };

  # The refinement this library hands to the traced fold as gen-algebra's `entryTransform`: an
  # entry's structured coordinates, its hop records, and the PER-ENTRY-LAZY substitution of that
  # entry's own refs. `value` resolves only when itself forced (L15.4) — forcing the chain spine,
  # this entry's coordinates, or any sibling computes `refs` (structurally strict over the
  # contribution's shape) but follows no ref. gen-algebra's non-interference law is what carries
  # that through the fold rather than around it, and the ref vocabulary below never crosses over.
  # `resolverFor` is field-indexed because E4/E5 name the SOURCE field as well as the target, and
  # `sourceAspect` is taken for the same reason one hop further: with it, the position a refusal
  # blames is the same field-headed address those diagnostics render. The parameter carries the
  # `source` prefix `resolveAll`'s resolver already uses, since `aspect` is also the name of the
  # TARGET coordinate each hop record below inherits from the scan.
  refineEntry = sourceAspect: resolverFor: field: entry: {
    inherit (entry.layer) scope rendered via;
    refs = map (r: { inherit (r) at aspect path; }) (fieldDeclarationsIn entry.value);
    value = substDeep (resolverFor field) {
      aspect = sourceAspect;
      inherit field;
    } entry.value;
  };

  # The value fold with its refs substituted + refined provenance + attr-name-level strict scan.
  foldMember =
    {
      schema,
      layers,
      strict,
      resolverFor,
    }:
    let
      schemaFields = attrNames schema.fields;
      # Attr-name-level scan: reads each layer value's attr NAMES, never the values (L15.2).
      violations = prelude.concatMap (
        l:
        map (f: {
          field = f;
          inherit (l) rendered;
          aspect = schema.aspect;
        }) (filter (f: !(elem f schemaFields)) (attrNames l.value))
      ) layers;

      defaultLabel = {
        scope = {
          aspect = schema.aspect;
        };
        rendered = "default";
        via = null;
      };

      folded = algebra.record.foldLayersTraced {
        inherit (schema) strategies defaults;
        layers = map (l: l.value) layers;
        layerNames = map layerLabel layers;
        inherit defaultLabel;
        entryTransform = refineEntry schema.aspect resolverFor;
      };

      # A `recursive` or `append` field one of whose contributions (or default, when contributions
      # exist) IS a ref: `recursive` raw-folds the ref record over other keys, while `append` raw-folds
      # `++` over a set and aborts. Both fold again over their resolved contributions (L3's other side).
      # That result is final: substituting into it would rewrite another aspect's value. Provenance
      # keeps the raw contributions. A default no layer contributes to is not folded, so there the ref
      # stands for any value.
      foldResolved =
        strategy: field: contributions:
        let
          at = {
            inherit (schema) aspect;
            inherit field;
          };
          resolve = resolverFor field;
          expect = if strategy == "recursive" then r: isAttrs r && !(isFieldDeclaration r) else isList;
          expectKind = if strategy == "recursive" then "attribute sets" else "lists";
          resolved =
            c:
            if !(isFieldDeclaration c) then
              substDeep resolve at c
            else
              let
                r = resolve { inherit (c) aspect path; };
              in
              if expect r then
                r
              else
                throw "gen-settings: cannot fold a reference into the '${strategy}' field ${renderAt at}: ${
                  renderAt { inherit (c) aspect path; }
                } resolves to ${
                  if isFieldDeclaration r then "another reference" else "a value of type '${typeOf r}'"
                }, and ${
                  if strategy == "append" then "an 'append'" else "a 'recursive'"
                } field folds ${expectKind}";
        in
        if contributions == [ ] then
          substDeep resolve at schema.defaults.${field}
        else
          (algebra.record.foldLayers {
            strategies.${field} = strategy;
            defaults.${field} = resolved schema.defaults.${field};
            layers = map (l: { ${field} = resolved l.value.${field}; }) contributions;
          }).${field};

      # Strict mode: an undeclared contribution is E2, fired when the result spine is first
      # forced (mirrors the L8 timing discipline); contribution values are never forced by it.
      guard =
        x:
        if strict && violations != [ ] then
          let
            v = head violations;
          in
          throw "gen-settings: undeclared field (E2): layer '${v.rendered}' contributes field '${v.field}' not declared by ${
            renderAt { inherit (v) aspect; }
          }"
        else
          x;
    in
    {
      # The marker survives `//` for `recursive`; for `append`, share the lazy `contributions`
      # list between `hasWholeRef` and `foldResolved` without forcing `v` (`++` on a set aborts).
      value = mapAttrs (
        field: v:
        let
          strategy = schema.strategies.${field} or "replace";
          subst = substDeep (resolverFor field) {
            inherit (schema) aspect;
            inherit field;
          } v;
        in
        if strategy == "recursive" && isFieldDeclaration v then
          foldResolved strategy field (filter (l: l.value ? ${field}) layers)
        else if strategy == "append" then
          let
            contributions = filter (l: l.value ? ${field}) layers;
            hasWholeRef =
              contributions != [ ]
              && (
                isFieldDeclaration schema.defaults.${field}
                || builtins.any (l: isFieldDeclaration l.value.${field}) contributions
              );
          in
          if hasWholeRef then foldResolved strategy field contributions else subst
        else
          subst
      ) (guard folded.value);
      provenance = guard folded.provenance;
      inherit violations;
    };
in
{
  inherit substDeep;

  # resolveOne { resolveRef ?; strict ? true; } schema layers -> { value; provenance; }
  # Standalone resolver: takes an external address-resolver (default throws E4). Rich batch-level
  # ref addressing (E4/E5) lives in resolveAll, where the batch/graph context exists.
  #
  # OPTIONS FIRST, THEN THE OPERANDS (rules 2 and 4): `resolveRef` and `strict`
  # leave for one closed options set, a `prelude.door` refused by name and catchably at `resolveOne
  # opts`'s own WHNF. The schema is configuration and the layers are the subject folded against it,
  # so `resolveOne { } schema` is a resolver mapped over layer stacks.
  resolveOne =
    prelude.door
      {
        name = "gen-settings.resolveOne";
        optional = [
          "resolveRef"
          "strict"
        ];
      }
      (
        o: schema: layers:
        let
          resolveRef =
            o.resolveRef or (
              {
                aspect,
                path,
              }:
              throw "gen-settings: unresolved ref (E4): no resolveRef supplied to resolveOne for target ${renderAt { inherit aspect; }}"
            );
          strict = o.strict or true;
          # Standalone: one resolver serves every field, so the field index is discarded here. The
          # batch resolver in resolveAll is the one that uses it.
          m = foldMember {
            inherit schema layers strict;
            resolverFor = _field: resolveRef;
          };
        in
        {
          inherit (m) value provenance;
        }
      );

  # resolveAll batch -> { value; provenance; graph; }
  #   batch = [ { schema; layers; key ? <aspect name>; strict ? true; } ]
  # Strict in structure, lazy in resolution: first force runs the E7 checks — duplicate display
  # key AND duplicate batch identity — and the conservative graph acyclicity check (L8/L17) —
  # forcing every contribution position to WHNF — before any resolved value. Ref routing
  # knot-ties by id_hash; laziness supplies evaluation order, static acyclicity guarantees
  # productivity (no toposort needed or performed).
  #
  # POSITIONAL (rule 4): the one required field is the operand itself, so its
  # arity is structural and the P1 `checkRequired` retires.
  resolveAll =
    batch:
    let
      keyed = map (m: m // { _key = m.key or m.schema.aspect.name; }) batch;
      keys = map (m: m._key) keyed;
      counts = foldl' (acc: k: acc // { ${k} = (acc.${k} or 0) + 1; }) { } keys;
      dupKeys = filter (k: counts.${k} > 1) (attrNames counts);

      theGraph = refGraph batch;
      checkedGraph = assertAcyclic theGraph;

      # The batch grouped by IDENTITY — the one index. `folds` is built from it and the E7
      # identity refusal below reads it, so a keying change cannot leave the guard behind (the
      # display axis and the identity axis were previously two independently-derived indexes with
      # an assumed, unenforced bijection between them). ADR-0016 leaves how two
      # members at one identity COMPOSE unsettled (premise-document OPEN 2.C); refusing by name
      # decides nothing about that and is the arm it names as available, so this collapses to a
      # named E7 rather than a silent first-wins fold or an invented precedence rule. It is also
      # the relaxable direction: if OPEN 2.C later settles toward composition, this refusal is the
      # single site that widens, and nothing that was accepted under it breaks.
      byIdentity = prelude.groupBy (m: m.schema.aspect.id_hash) keyed;
      dupIdentities = filter (h: length byIdentity.${h} > 1) (attrNames byIdentity);

      # Folds keyed by aspect id_hash (ref routing is by identity, never by display key).
      # `head ms` keeps today's first-wins behaviour on every non-colliding batch byte-identical —
      # the collapsed intermediate still forms on a colliding batch, but is unreachable because
      # every accessor below routes through `gate`, which refuses first via `dupIdentities`.
      folds = mapAttrs (
        _h: ms:
        let
          m = head ms;
        in
        foldMember {
          inherit (m) schema layers;
          strict = m.strict or true;
          # Knot-tied: the resolver reaches back through `folds`, and nothing forces it until
          # an entry's own value is forced — by which point `folds` is the value we came
          # through. The fold's non-interference law is what keeps that from being a cycle.
          resolverFor = resolveRefFrom m.schema.aspect;
        }
      ) byIdentity;

      # Rich resolver carrying the source (aspect, field) so E4/E5 name both endpoints (L10).
      resolveRefFrom =
        sourceAspect: sourceField:
        {
          aspect,
          path,
        }:
        let
          entry = folds.${aspect.id_hash} or null;
        in
        if entry == null then
          throw "gen-settings: unresolved ref (E4): ${
            renderAt {
              aspect = sourceAspect;
              field = sourceField;
            }
          } references ${renderAt { inherit aspect; }} which is not present in the batch"
        else
          walkPath sourceAspect sourceField aspect path (resolvedValueOf aspect.id_hash);

      walkPath =
        sourceAspect: sourceField: targetAspect: path: rootVal:
        foldl' (
          acc: comp:
          if isAttrs acc && acc ? ${comp} then
            acc.${comp}
          else
            throw "gen-settings: bad ref path (E5): ${
              renderAt {
                aspect = sourceAspect;
                field = sourceField;
              }
            } -> ${
              renderAt {
                aspect = targetAspect;
                inherit path;
              }
            }: component '${comp}' not present in the resolved value"
        ) rootVal path;

      resolvedValueOf = h: folds.${h}.value;

      # The fold already emitted the refined chains, so this is the read, not a second pass over them.
      resolvedProvOf = h: folds.${h}.provenance;

      # Definition-time gate at first force of the result: E7 (display key, then identity), then
      # acyclicity (which also forces every contribution to WHNF via the graph scan), then the
      # (still-lazy) resolved attrset. The identity arm is second so a batch violating both keeps
      # today's message on the display axis unchanged.
      gate =
        x:
        if dupKeys != [ ] then
          throw "gen-settings: duplicate batch key (E7): '${head dupKeys}'"
        else if dupIdentities != [ ] then
          let
            h = head dupIdentities;
            culprits = map (m: "'${m._key}' (${renderAt { aspect = m.schema.aspect; }})") byIdentity.${h};
          in
          throw "gen-settings: duplicate batch identity (E7): '${shortHash h}' shared by ${concatStringsSep " and " culprits}"
        else
          seq checkedGraph x;
    in
    {
      value = gate (
        listToAttrs (
          map (m: {
            name = m._key;
            value = resolvedValueOf m.schema.aspect.id_hash;
          }) keyed
        )
      );
      provenance = gate (
        listToAttrs (
          map (m: {
            name = m._key;
            value = resolvedProvOf m.schema.aspect.id_hash;
          }) keyed
        )
      );
      # checkedGraph, not theGraph: assertAcyclic is check-then-return (identity on an acyclic
      # graph, E3 on a cyclic one — ci/tests/static-graph.nix's test-assertAcyclic-identity), so
      # this is byte-identical to theGraph on every acyclic batch and is the one view of validity
      # `.value` already gates on (:242/:323 above). Returning theGraph here let `.graph` deepSeq
      # clean on a batch whose `.value` throws E3 — two views of one result disagreeing about
      # validity.
      #
      # `gate`, not `checkedGraph` bare: E7 (either arm) must refuse `.graph` too, or a consumer
      # gating on `.graph` alone passes a batch `.value` rejects — the same two-views class,
      # surviving on the E7 axis until this line. `resolveAll` returns exactly `{ value;
      # provenance; graph; }`, and EVERY one of the three routes through `gate` — a fourth
      # accessor added later without it silently reopens this defect.
      graph = gate checkedGraph;
    };
}
