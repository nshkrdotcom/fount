defmodule Fount.Intelligence.Pipelines.Identity do
  @moduledoc """
  Cross-Scene Identity, Alias & Character Relationship Matching Pipeline.

  Generates candidate alias pairs using token containment, honorific/prefix stripping,
  and symmetric bigram similarity. Verifies relationships using negative scene constraints
  and System One question bundles, then performs constrained graph assembly to unify
  aliases and temporal versions without contradictory merges.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Context, Definition, ResourceLimits, Stage}
  alias Fount.Intelligence.Pipelines.Questions

  @doc "Builds the Identity pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :identity_pipeline,
      version: 1,
      name: "Screenplay Cross-Scene Identity & Alias Matching Pipeline",
      stages: [
        Stage.new!(
          id: :generate_pairs,
          type: :deterministic,
          handler: &__MODULE__.generate_pairs/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :verify_pairs,
          type: :system_one_pack,
          depends_on: [:generate_pairs],
          handler: __MODULE__,
          config: %{
            questions: Questions.Identity.prepared(),
            concurrency: Keyword.get(opts, :concurrency, 8),
            gating: %{act_threshold: 0.85, review_threshold: 0.65, margin: 0.20}
          }
        ),
        Stage.new!(
          id: :assemble_identities,
          type: :assembly,
          depends_on: [:generate_pairs, :verify_pairs],
          handler: &__MODULE__.assemble_identities/3
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Stage 1: Generate Candidate Identity Pairs
  # ============================================================================

  @doc "Generates candidate character pairs for identity and alias resolution."
  def generate_pairs(context, inputs, _config) do
    {characters, occurrences} = extract_characters_and_occurrences(context, inputs)

    # Build scene co-occurrence map: MapSet of {char_a, char_b} that speak in the same scene
    co_occurrences = build_co_occurrence_set(occurrences, characters)

    # Generate pairwise candidate combinations
    candidate_pairs =
      characters
      |> pair_combinations()
      |> Enum.flat_map(fn {c1, c2} ->
        case evaluate_pair_hypothesis(c1, c2, co_occurrences) do
          {:candidate, hypothesis} -> [hypothesis]
          :ignore -> []
        end
      end)

    alias_source =
      if is_binary(context.source) do
        Context.screenplay(context)
        |> Fount.Query.elements(:action)
        |> Enum.map_join("\n", &Context.admissible_text(&1.text || ""))
      else
        ""
      end

    candidate_pairs =
      Enum.map(
        candidate_pairs ++ generic_repeat_pairs(characters),
        &add_alias_support(&1, alias_source)
      )

    limits = Context.resource_limits(context)
    {evaluated_pairs, unassessed_pairs} = ResourceLimits.apply_pair_limit(candidate_pairs, limits)

    {:ok,
     %{
       characters: characters,
       occurrences: occurrences,
       pairs: evaluated_pairs,
       unassessed_pairs: unassessed_pairs,
       total_pairs: length(candidate_pairs),
       evaluated_pairs_count: length(evaluated_pairs),
       unassessed_pairs_count: length(unassessed_pairs),
       co_occurrences: co_occurrences
     }}
  end

  defp generic_repeat_pairs(characters) do
    characters
    |> Enum.filter(
      &(&1.display_name in ~w(GUARD COP NURSE MAN WOMAN CLERK TECHNICIAN ORDERLY WAITER DRIVER WORKER))
    )
    |> Enum.group_by(& &1.display_name)
    |> Enum.flat_map(fn {_name, members} ->
      members
      |> Enum.sort_by(&(get_in(&1, [:evidence, :byte_start]) || 0))
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [a, b] -> generic_repeat_pair(a, b) end)
    end)
  end

  defp generic_repeat_pair(a, b) do
    {:candidate, pair} =
      build_basic_candidate(a.display_name, b.display_name, a, b, :alias_candidate, false, 0.5)

    Map.put(pair, :generic_repeat?, true)
  end

  defp add_alias_support(pair, source) when is_binary(source) do
    names = [pair.char_a.display_name, pair.char_b.display_name]

    supported =
      Enum.any?(names, fn name ->
        other = Enum.find(names, &(&1 != name)) || name
        String.contains?(source, name <> " is " <> other)
      end)

    alias_context =
      if supported do
        source
        |> String.split("\n")
        |> Enum.find("", fn line ->
          Enum.all?(names, &String.contains?(line, &1))
        end)
        |> String.slice(0, 500)
      end

    pair |> Map.put(:explicit_alias?, supported) |> Map.put(:alias_context, alias_context)
  end

  defp extract_characters_and_occurrences(context, inputs) do
    cond do
      is_map(inputs[:assemble_cast]) ->
        cast_data = inputs[:assemble_cast]
        {cast_data.characters, cast_data.occurrences}

      is_map(inputs[:cast]) ->
        cast_data = inputs[:cast]
        {cast_data.characters, cast_data.occurrences}

      is_map(context.artifacts[:assemble_cast]) ->
        cast_data = context.artifacts[:assemble_cast].data
        {cast_data.characters, cast_data.occurrences}

      is_map(context.artifacts[:cast]) ->
        cast_data = context.artifacts[:cast].data
        {cast_data.characters, cast_data.occurrences}

      true ->
        {[], []}
    end
  end

  defp build_co_occurrence_set(occurrences, characters) do
    name_to_id =
      Map.new(characters, fn c ->
        {c.display_name, c.entity_id}
      end)

    occurrences
    |> Enum.reject(
      &(Map.get(&1, :role) in [:physical_presence, :mentioned] or is_nil(&1.scene_ordinal))
    )
    |> Enum.group_by(& &1.scene_ordinal, &occurrence_entity_id(&1, name_to_id))
    |> Enum.reduce(MapSet.new(), fn {_scene, ids}, acc ->
      unique_ids = Enum.reject(Enum.uniq(ids), &is_nil/1)

      pair_combinations(unique_ids)
      |> Enum.reduce(acc, fn {id1, id2}, set_acc ->
        set_acc
        |> MapSet.put(order_pair(id1, id2))
      end)
    end)
  end

  defp occurrence_entity_id(occ, name_to_id) do
    cond do
      Map.get(occ, :entity_id) -> occ.entity_id
      Map.get(occ, :character_id) -> occ.character_id
      Map.get(occ, :id) -> occ.id
      Map.get(occ, :character_name) -> Map.get(name_to_id, occ.character_name)
      true -> nil
    end
  end

  @doc "Orders an ID or string pair canonically."
  def ordered_pair(a, b), do: order_pair(a, b)

  @doc "Resolves pair relationship from pair decisions and hypotheses."
  def resolve_pair_rel(pair, decisions), do: resolve_pair_relationship(pair, decisions)

  @doc "Builds constrained clusters from characters, identical pairs, and cannot-links."
  def build_clusters(characters, identical_pairs, cannot_links),
    do: build_constrained_clusters(characters, identical_pairs, cannot_links)

  defp order_pair(a, b) do
    if a <= b, do: {a, b}, else: {b, a}
  end

  defp pair_combinations([]), do: []
  defp pair_combinations([_]), do: []

  defp pair_combinations([head | tail]) do
    Enum.map(tail, &{head, &1}) ++ pair_combinations(tail)
  end

  defp evaluate_pair_hypothesis(c1, c2, co_occurrences) do
    name1 = c1.display_name
    name2 = c2.display_name

    u1 = String.upcase(String.trim(name1))
    u2 = String.upcase(String.trim(name2))

    co_occurring? = MapSet.member?(co_occurrences, order_pair(c1.entity_id, c2.entity_id))

    classify_and_build_candidate(u1, u2, c1, c2, name1, name2, co_occurring?)
  end

  defp classify_and_build_candidate(u1, u2, c1, c2, name1, name2, co_occurring?) do
    cond do
      u1 == u2 ->
        :ignore

      numbered_role_mismatch?(u1, u2) ->
        :ignore

      temporal_version_pattern?(u1, u2) ->
        {base_name, version_name} = temporal_endpoints(u1, u2, name1, name2)
        build_temporal_candidate(u1, u2, c1, c2, base_name, version_name, co_occurring?)

      match_hyp = detect_name_match_hypothesis(u1, u2, co_occurring?) ->
        {hyp, conf} = match_hyp
        build_basic_candidate(u1, u2, c1, c2, hyp, co_occurring?, conf)

      true ->
        :ignore
    end
  end

  defp detect_name_match_hypothesis(u1, u2, co_occurring?) do
    cond do
      honorific_variant?(u1, u2) ->
        {if(co_occurring?, do: :family_relative, else: :alias_candidate), 0.88}

      token_containment?(u1, u2) ->
        {if(co_occurring?, do: :family_relative, else: :identical), 0.90}

      not co_occurring? and string_similarity(u1, u2) >= 0.84 ->
        {:identical, 0.85}

      true ->
        nil
    end
  end

  defp build_temporal_candidate(_u1, _u2, c1, c2, base_name, version_name, co_occurring?) do
    {:candidate,
     %{
       id: "pair:#{Fount.ID.hash(c1.entity_id <> "::" <> c2.entity_id)}",
       char_a: c1,
       char_b: c2,
       relationship_hypothesis: :temporal_version,
       base_name: base_name,
       version_name: version_name,
       co_occurring: co_occurring?,
       confidence_hint: 0.95
     }}
  end

  defp build_basic_candidate(_u1, _u2, c1, c2, hypothesis, co_occurring?, confidence) do
    {:candidate,
     %{
       id: "pair:#{Fount.ID.hash(c1.entity_id <> "::" <> c2.entity_id)}",
       char_a: c1,
       char_b: c2,
       relationship_hypothesis: hypothesis,
       co_occurring: co_occurring?,
       confidence_hint: confidence
     }}
  end

  defp numbered_role_mismatch?(u1, u2) do
    r1 = Regex.run(~r/^(.*?)\s*#?(\d+)$/, u1)
    r2 = Regex.run(~r/^(.*?)\s*#?(\d+)$/, u2)

    case {r1, r2} do
      {[_, prefix1, num1], [_, prefix2, num2]} ->
        clean_p1 = prefix1 |> String.trim() |> String.trim_trailing("#") |> String.trim()
        clean_p2 = prefix2 |> String.trim() |> String.trim_trailing("#") |> String.trim()
        clean_p1 == clean_p2 and num1 != num2

      _ ->
        false
    end
  end

  defp strip_temporal_prefix(u) do
    cond do
      String.starts_with?(u, "YOUNG ") -> String.trim_leading(u, "YOUNG ")
      String.starts_with?(u, "OLD ") -> String.trim_leading(u, "OLD ")
      true -> nil
    end
  end

  defp temporal_version_pattern?(u1, u2) do
    strip_temporal_prefix(u1) == u2 or strip_temporal_prefix(u2) == u1
  end

  defp temporal_endpoints(u1, _u2, name1, name2) do
    if strip_temporal_prefix(u1) != nil do
      {name2, name1}
    else
      {name1, name2}
    end
  end

  defp honorific_variant?(u1, u2) do
    prefixes = [
      "DR. ",
      "DR ",
      "MR. ",
      "MR ",
      "MS. ",
      "MS ",
      "MRS. ",
      "MRS ",
      "OFFICER ",
      "AGENT ",
      "DETECTIVE "
    ]

    stripped1 = strip_prefixes(u1, prefixes)
    stripped2 = strip_prefixes(u2, prefixes)

    (stripped1 != u1 or stripped2 != u2) and
      (stripped1 == stripped2 or token_containment?(stripped1, stripped2))
  end

  defp strip_prefixes(str, prefixes) do
    Enum.reduce(prefixes, str, fn prefix, acc ->
      if String.starts_with?(acc, prefix), do: String.trim_leading(acc, prefix), else: acc
    end)
  end

  defp token_containment?(u1, u2) do
    tokens1 = String.split(u1, ~r/\s+/)
    tokens2 = String.split(u2, ~r/\s+/)

    set1 = MapSet.new(tokens1)
    set2 = MapSet.new(tokens2)

    (MapSet.subset?(set1, set2) or MapSet.subset?(set2, set1)) and
      MapSet.intersection(set1, set2) |> MapSet.size() > 0
  end

  defp string_similarity(s1, s2) do
    set1 = MapSet.new(bigrams(s1))
    set2 = MapSet.new(bigrams(s2))

    total = MapSet.size(set1) + MapSet.size(set2)

    if total == 0 do
      0.0
    else
      intersection = MapSet.intersection(set1, set2) |> MapSet.size()
      2.0 * intersection / total
    end
  end

  defp bigrams(str) do
    chars = String.graphemes(str)

    if length(chars) < 2,
      do: [],
      else: Enum.zip(chars, tl(chars)) |> Enum.map(fn {a, b} -> a <> b end)
  end

  # ============================================================================
  # System One Pack Callbacks
  # ============================================================================

  @impl Fount.Intelligence.Pipeline.StageHandler
  def packs(_context, inputs) do
    pairs = get_in(inputs, [:generate_pairs, :pairs]) || []

    # Emit 1 pack per candidate pair so each pack's id matches pair.id directly
    Enum.map(pairs, fn pair ->
      %{
        id: pair.id,
        pair: pair,
        state: %{
          pair_id: pair.id,
          entity_id_a: pair.char_a.entity_id,
          entity_id_b: pair.char_b.entity_id,
          name_a: pair.char_a.display_name,
          name_b: pair.char_b.display_name,
          co_occurring: pair.co_occurring,
          relationship_hypothesis: pair.relationship_hypothesis,
          explicit_alias: Map.get(pair, :explicit_alias?, false),
          generic_repeat: Map.get(pair, :generic_repeat?, false),
          context_a: Map.get(pair.char_a, :identity_context, %{}),
          context_b: Map.get(pair.char_b, :identity_context, %{}),
          alias_context: Map.get(pair, :alias_context),
          evidence_a: pair.char_a.evidence,
          evidence_b: pair.char_b.evidence
        }
      }
    end)
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def to_pack(pack, _context) do
    questions =
      if is_map(pack) and Map.has_key?(pack, :pair),
        do: Questions.Identity.pair_questions(pack.pair),
        else: Questions.Identity.prepared()

    {pack.state, questions}
  end

  # ============================================================================
  # Stage 3: Constrained Graph Assembly
  # ============================================================================

  @doc "Assembles canonical identities, alias sets, and temporal versions into character profiles."
  def assemble_identities(_context, inputs, _config) do
    gen_data = inputs[:generate_pairs] || %{}
    verify_data = inputs[:verify_pairs] || %{}

    characters = Map.get(gen_data, :characters, [])
    occurrences = Map.get(gen_data, :occurrences, [])
    pairs = Map.get(gen_data, :pairs, [])
    co_occurrences = Map.get(gen_data, :co_occurrences, MapSet.new())
    decisions = Map.get(verify_data, :decisions, %{})

    # Process pairs and determine verified relationships
    verified_pairs =
      Enum.map(pairs, fn pair ->
        rel = resolve_pair_relationship(pair, decisions)
        Map.put(pair, :resolved_relationship, rel)
      end)

    # Filter to identical pairs that do not co-occur
    identical_pairs =
      Enum.filter(
        verified_pairs,
        &(&1.resolved_relationship == :identical and
            (not &1.co_occurring or Map.get(&1, :explicit_alias?, false)))
      )

    # Constrained Connected Components with cannot-link constraints bound to entity IDs
    alias_links =
      MapSet.new(
        Enum.map(
          Enum.filter(identical_pairs, &Map.get(&1, :explicit_alias?, false)),
          &order_pair(&1.char_a.entity_id, &1.char_b.entity_id)
        )
      )

    cannot_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :distinct_different))
      |> Enum.reduce(MapSet.difference(co_occurrences, alias_links), fn pair, acc ->
        MapSet.put(acc, order_pair(pair.char_a.entity_id, pair.char_b.entity_id))
      end)

    {clusters, conflicts} =
      build_constrained_clusters(
        characters,
        identical_pairs,
        cannot_links
      )

    # Map from old entity_id to canonical entity_id for remapping occurrences
    id_remap =
      Enum.reduce(clusters, %{}, fn cluster, acc ->
        Enum.reduce(cluster.member_ids, acc, &Map.put(&2, &1, cluster.entity_id))
      end)

    # Index canonical character entity_id by name
    name_to_entity_id =
      Enum.reduce(clusters, %{}, fn cluster, acc ->
        acc = Map.put(acc, cluster.display_name, cluster.entity_id)

        Enum.reduce(cluster.aliases, acc, fn alias_name, inner_acc ->
          Map.put(inner_acc, alias_name, cluster.entity_id)
        end)
      end)

    # Temporal version links with canonical IDs bound to entity IDs
    temporal_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :temporal_version))
      |> Enum.map(fn p ->
        base_name = Map.get(p, :base_name) || p.char_a.display_name
        version_name = Map.get(p, :version_name) || p.char_b.display_name

        %{
          version_name: version_name,
          base_name: base_name,
          version_entity_id: Map.get(id_remap, p.char_b.entity_id, p.char_b.entity_id),
          base_entity_id: Map.get(id_remap, p.char_a.entity_id, p.char_a.entity_id),
          pair_id: p.id
        }
      end)

    # Family relative links
    family_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :family_relative))
      |> Enum.map(fn p ->
        %{
          char_a: p.char_a.display_name,
          char_b: p.char_b.display_name,
          entity_a: Map.get(id_remap, p.char_a.entity_id, p.char_a.entity_id),
          entity_b: Map.get(id_remap, p.char_b.entity_id, p.char_b.entity_id)
        }
      end)

    unassessed_pairs = Map.get(gen_data, :unassessed_pairs, [])

    unresolved_pairs =
      Enum.filter(verified_pairs, &(&1.resolved_relationship == :ambiguous))
      |> Enum.map(& &1.id)

    complete_coverage =
      unresolved_pairs == [] and conflicts == [] and unassessed_pairs == []

    result = %{
      canonical_characters: clusters,
      total_canonical_characters: length(clusters),
      name_to_entity_id: name_to_entity_id,
      id_remap: id_remap,
      temporal_version_links: temporal_links,
      family_relative_links: family_links,
      verified_pair_count: length(verified_pairs),
      total_occurrences: length(occurrences),
      conflicts: conflicts,
      coverage: %{
        complete: complete_coverage,
        unresolved_pairs: unresolved_pairs,
        conflicts: conflicts,
        unassessed_pairs: Enum.map(unassessed_pairs, & &1.id)
      }
    }

    {:ok, result}
  end

  defp resolve_pair_relationship(pair, decisions) do
    pair_decisions = Map.get(decisions, pair.id, %{})

    same_person_dec =
      Map.get(pair_decisions, "same_person") || Map.get(pair_decisions, :same_person)

    relationship_dec =
      Map.get(pair_decisions, "relationship") || Map.get(pair_decisions, :relationship)

    same_person_ans = settled_answer(same_person_dec)
    rel_ans = settled_answer(relationship_dec)

    pair =
      if Map.get(pair, :explicit_alias?, false), do: %{pair | co_occurring: false}, else: pair

    contradictory_answers? =
      match?(%{noul: n} when n >= 0.85, same_person_ans) and
        match?(
          %{choice: choice}
          when choice in [
                 "distinct_different",
                 :distinct_different,
                 "distinct_people",
                 :distinct_people
               ],
          rel_ans
        )

    cond do
      contradictory_answers? ->
        :ambiguous

      match?(
        %{choice: choice}
        when choice in [
               "distinct_different",
               :distinct_different,
               "distinct_people",
               :distinct_people
             ],
        rel_ans
      ) and not match?(%{noul: n} when n >= 0.85, same_person_ans) ->
        :distinct_different

      true ->
        resolve_by_answers(pair, same_person_ans, rel_ans)
    end
  end

  defp settled_answer(%{outcome: outcome, answer: answer})
       when outcome in [:act, :confident_yes, :confident_no], do: answer

  defp settled_answer(_), do: nil

  defp resolve_by_answers(pair, %{noul: noul}, %{choice: choice}) when is_number(noul) do
    relationship = normalize_choice_atom(choice)

    if relationship == :identical and noul < 0.85 do
      :ambiguous
    else
      resolve_by_choice(relationship, pair.co_occurring, pair.relationship_hypothesis)
    end
  end

  defp resolve_by_answers(_pair, _same_person_ans, _rel_ans), do: :ambiguous

  defp resolve_by_choice(:identical, true, _hyp), do: :distinct_different
  defp resolve_by_choice(:identical, false, _hyp), do: :identical
  defp resolve_by_choice(:temporal_version, _co_occ, _hyp), do: :temporal_version
  defp resolve_by_choice(:family_relative, _co_occ, _hyp), do: :family_relative
  defp resolve_by_choice(:distinct_different, _co_occ, _hyp), do: :distinct_different
  defp resolve_by_choice(_other, _co_occ, _hyp), do: :ambiguous

  defp normalize_choice_atom(choice) when is_atom(choice) do
    case choice do
      :same_person -> :identical
      :distinct_people -> :distinct_different
      other -> other
    end
  end

  defp normalize_choice_atom(choice) when is_binary(choice) do
    case String.downcase(String.trim(choice)) do
      "identical" -> :identical
      "same_person" -> :identical
      "temporal_version" -> :temporal_version
      "family_relative" -> :family_relative
      "distinct_different" -> :distinct_different
      "distinct_people" -> :distinct_different
      _ -> :ambiguous
    end
  end

  defp normalize_choice_atom(_), do: :ambiguous

  defp build_constrained_clusters(characters, identical_pairs, co_occurrences) do
    cannot_link = build_cannot_link_set(characters, co_occurrences)

    initial_components =
      Map.new(characters, fn c ->
        {c.entity_id, %{canonical: c, members: [c]}}
      end)

    {final_components, conflicts} =
      Enum.reduce(identical_pairs, {initial_components, []}, fn pair, {comps, confs} ->
        maybe_merge_pair_components(pair, comps, cannot_link, confs)
      end)

    {format_cluster_components(final_components), conflicts}
  end

  defp build_cannot_link_set(characters, co_occurrences) do
    characters
    |> pair_combinations()
    |> Enum.reduce(co_occurrences, fn {c1, c2}, acc ->
      u1 = String.upcase(String.trim(c1.display_name))
      u2 = String.upcase(String.trim(c2.display_name))

      if numbered_role_mismatch?(u1, u2) do
        MapSet.put(acc, order_pair(c1.entity_id, c2.entity_id))
      else
        acc
      end
    end)
  end

  defp maybe_merge_pair_components(pair, comps, cannot_link, confs) do
    comp_a = Map.get(comps, pair.char_a.entity_id)
    comp_b = Map.get(comps, pair.char_b.entity_id)

    cond do
      is_nil(comp_a) or is_nil(comp_b) ->
        {comps, confs}

      comp_a.canonical.entity_id == comp_b.canonical.entity_id ->
        {comps, confs}

      Enum.any?(comp_a.members, fn m_a ->
        members_cannot_link?(m_a, comp_b.members, cannot_link)
      end) ->
        conflict = %{
          pair_id: pair.id,
          char_a_id: pair.char_a.entity_id,
          char_b_id: pair.char_b.entity_id,
          char_a_name: pair.char_a.display_name,
          char_b_name: pair.char_b.display_name,
          reason: :cannot_link_contradiction
        }

        {comps, [conflict | confs]}

      true ->
        {apply_component_merge(comp_a, comp_b, comps), confs}
    end
  end

  defp members_cannot_link?(m_a, b_members, cannot_link) do
    Enum.any?(b_members, fn m_b ->
      MapSet.member?(cannot_link, order_pair(m_a.entity_id, m_b.entity_id))
    end)
  end

  defp apply_component_merge(comp_a, comp_b, comps) do
    merged_members = comp_a.members ++ comp_b.members
    primary = Enum.max_by(merged_members, & &1.occurrence_count)

    new_comp = %{
      canonical: primary,
      members: merged_members
    }

    Enum.reduce(merged_members, comps, fn m, acc ->
      Map.put(acc, m.entity_id, new_comp)
    end)
  end

  defp format_cluster_components(final_components) do
    final_components
    |> Map.values()
    |> Enum.uniq_by(& &1.canonical.entity_id)
    |> Enum.map(&format_canonical_cluster/1)
    |> Enum.sort_by(& &1.occurrence_count, :desc)
  end

  defp format_canonical_cluster(comp) do
    primary = comp.canonical

    aliases =
      comp.members
      |> Enum.map(& &1.display_name)
      |> Enum.reject(&(&1 == primary.display_name))
      |> Enum.uniq()

    total_count = Enum.sum(Enum.map(comp.members, &(Map.get(&1, :occurrence_count) || 1)))
    all_occ_ids = Enum.flat_map(comp.members, &(Map.get(&1, :occurrence_ids) || []))

    %{
      entity_id: primary.entity_id,
      member_ids: Enum.map(comp.members, & &1.entity_id),
      display_name: primary.display_name,
      aliases: aliases,
      occurrence_count: total_count,
      occurrence_ids: all_occ_ids,
      evidence: Map.get(primary, :evidence)
    }
  end
end
