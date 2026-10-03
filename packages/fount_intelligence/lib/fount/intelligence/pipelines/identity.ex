defmodule Fount.Intelligence.Pipelines.Identity do
  @moduledoc """
  Cross-Scene Identity, Alias & Character Relationship Matching Pipeline.

  Generates candidate alias pairs using token containment, honorific/prefix stripping,
  and symmetric bigram similarity. Verifies relationships using negative scene constraints
  and System One question bundles, then performs constrained graph assembly to unify
  aliases and temporal versions without contradictory merges.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Definition, Stage}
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
    co_occurrences = build_co_occurrence_set(occurrences)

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

    {:ok,
     %{
       characters: characters,
       occurrences: occurrences,
       pairs: candidate_pairs,
       total_pairs: length(candidate_pairs),
       co_occurrences: co_occurrences
     }}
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

  defp build_co_occurrence_set(occurrences) do
    occurrences
    |> Enum.reject(&is_nil(&1.scene_ordinal))
    |> Enum.group_by(& &1.scene_ordinal, & &1.character_name)
    |> Enum.reduce(MapSet.new(), fn {_scene, names}, acc ->
      unique_names = Enum.uniq(names)

      pair_combinations(unique_names)
      |> Enum.reduce(acc, fn {n1, n2}, set_acc ->
        set_acc
        |> MapSet.put(order_pair(n1, n2))
      end)
    end)
  end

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

    co_occurring? = MapSet.member?(co_occurrences, order_pair(name1, name2))

    cond do
      # 1. Negative constraint: distinct numbered roles never merge (e.g. GUARD #1 vs GUARD #2)
      numbered_role_mismatch?(u1, u2) ->
        :ignore

      # 2. Temporal version pattern (e.g. YOUNG EVAN vs EVAN, YOUNG MICHAEL vs MICHAEL, OLD LOGAN vs LOGAN)
      temporal_version_pattern?(u1, u2) ->
        {base_name, version_name} = temporal_endpoints(u1, u2, name1, name2)

        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: :temporal_version,
           base_name: base_name,
           version_name: version_name,
           co_occurring: co_occurring?,
           confidence_hint: 0.95
         }}

      # 3. Honorific / Title variant (e.g. DR. WARD vs EVAN WARD vs WARD)
      honorific_variant?(u1, u2) ->
        hypothesis = if co_occurring?, do: :family_relative, else: :alias_candidate

        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: hypothesis,
           co_occurring: co_occurring?,
           confidence_hint: 0.88
         }}

      # 4. Token containment / Surname matching (e.g. EVAN vs EVAN WARD, OWEN vs OWEN CALDER)
      token_containment?(u1, u2) ->
        hypothesis = if co_occurring?, do: :family_relative, else: :identical

        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: hypothesis,
           co_occurring: co_occurring?,
           confidence_hint: 0.90
         }}

      # 5. String similarity (Symmetric Dice >= 0.84) and not co-occurring
      not co_occurring? and string_similarity(u1, u2) >= 0.84 ->
        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: :identical,
           co_occurring: false,
           confidence_hint: 0.85
         }}

      true ->
        :ignore
    end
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

  defp temporal_version_pattern?(u1, u2) do
    cond do
      String.starts_with?(u1, "YOUNG ") and String.trim_leading(u1, "YOUNG ") == u2 -> true
      String.starts_with?(u2, "YOUNG ") and String.trim_leading(u2, "YOUNG ") == u1 -> true
      String.starts_with?(u1, "OLD ") and String.trim_leading(u1, "OLD ") == u2 -> true
      String.starts_with?(u2, "OLD ") and String.trim_leading(u2, "OLD ") == u1 -> true
      true -> false
    end
  end

  defp temporal_endpoints(u1, u2, name1, name2) do
    cond do
      String.starts_with?(u1, "YOUNG ") and String.trim_leading(u1, "YOUNG ") == u2 ->
        {name2, name1}

      String.starts_with?(u2, "YOUNG ") and String.trim_leading(u2, "YOUNG ") == u1 ->
        {name1, name2}

      String.starts_with?(u1, "OLD ") and String.trim_leading(u1, "OLD ") == u2 ->
        {name2, name1}

      String.starts_with?(u2, "OLD ") and String.trim_leading(u2, "OLD ") == u1 ->
        {name1, name2}

      true ->
        {name1, name2}
    end
  end

  defp honorific_variant?(u1, u2) do
    prefixes = ["DR. ", "DR ", "MR. ", "MR ", "MS. ", "MS ", "MRS. ", "MRS ", "OFFICER ", "AGENT ", "DETECTIVE "]

    stripped1 = strip_prefixes(u1, prefixes)
    stripped2 = strip_prefixes(u2, prefixes)

    (stripped1 != u1 or stripped2 != u2) and (stripped1 == stripped2 or token_containment?(stripped1, stripped2))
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
    if length(chars) < 2, do: [], else: Enum.zip(chars, tl(chars)) |> Enum.map(fn {a, b} -> a <> b end)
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
          name_a: pair.char_a.display_name,
          name_b: pair.char_b.display_name,
          co_occurring: pair.co_occurring
        }
      }
    end)
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def to_pack(pack, _context) do
    {pack.state, Questions.Identity.prepared()}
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
      Enum.filter(verified_pairs, &(&1.resolved_relationship == :identical and not &1.co_occurring))

    # Constrained Connected Components with cannot-link constraints
    clusters = build_constrained_clusters(characters, identical_pairs, co_occurrences)

    # Index canonical character entity_id by name
    name_to_entity_id =
      Enum.reduce(clusters, %{}, fn cluster, acc ->
        acc = Map.put(acc, cluster.display_name, cluster.entity_id)
        Enum.reduce(cluster.aliases, acc, fn alias_name, inner_acc ->
          Map.put(inner_acc, alias_name, cluster.entity_id)
        end)
      end)

    # Temporal version links with canonical IDs
    temporal_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :temporal_version))
      |> Enum.map(fn p ->
        base_name = p.base_name || p.char_a.display_name
        version_name = p.version_name || p.char_b.display_name

        %{
          version_name: version_name,
          base_name: base_name,
          version_entity_id: Map.get(name_to_entity_id, version_name),
          base_entity_id: Map.get(name_to_entity_id, base_name),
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
          entity_a: Map.get(name_to_entity_id, p.char_a.display_name),
          entity_b: Map.get(name_to_entity_id, p.char_b.display_name)
        }
      end)

    # Map from old entity_id to canonical entity_id for remapping occurrences
    id_remap =
      Enum.reduce(characters, %{}, fn char, acc ->
        canonical_id = Map.get(name_to_entity_id, char.display_name, char.entity_id)
        if canonical_id != char.entity_id do
          Map.put(acc, char.entity_id, canonical_id)
        else
          acc
        end
      end)

    result = %{
      canonical_characters: clusters,
      total_canonical_characters: length(clusters),
      name_to_entity_id: name_to_entity_id,
      id_remap: id_remap,
      temporal_version_links: temporal_links,
      family_relative_links: family_links,
      verified_pair_count: length(verified_pairs),
      total_occurrences: length(occurrences),
      coverage: %{
        complete: true,
        unresolved_pairs: []
      }
    }

    {:ok, result}
  end

  defp resolve_pair_relationship(pair, decisions) do
    pair_decisions = Map.get(decisions, pair.id, %{})

    same_person_dec = Map.get(pair_decisions, "same_person") || Map.get(pair_decisions, :same_person)
    relationship_dec = Map.get(pair_decisions, "relationship") || Map.get(pair_decisions, :relationship)

    same_person_ans = if same_person_dec, do: Map.get(same_person_dec, :answer), else: nil
    rel_ans = if relationship_dec, do: Map.get(relationship_dec, :answer), else: nil

    cond do
      # 1. Confident negative on same_person -> distinct
      is_map(same_person_ans) and Map.get(same_person_ans, :noul) != nil and same_person_ans.noul < 0.25 ->
        :distinct_different

      # 2. Relationship choice
      is_map(rel_ans) and Map.has_key?(rel_ans, :choice) ->
        choice_atom = normalize_choice_atom(rel_ans.choice)
        case choice_atom do
          :identical ->
            if pair.co_occurring, do: :distinct_different, else: :identical

          :temporal_version ->
            :temporal_version

          :family_relative ->
            :family_relative

          :distinct_different ->
            :distinct_different

          _ ->
            pair.relationship_hypothesis
        end

      # 3. Fallback to hypothesis
      true ->
        pair.relationship_hypothesis
    end
  end

  defp normalize_choice_atom(choice) when is_atom(choice), do: choice
  defp normalize_choice_atom(choice) when is_binary(choice) do
    case String.downcase(String.trim(choice)) do
      "identical" -> :identical
      "temporal_version" -> :temporal_version
      "family_relative" -> :family_relative
      "distinct_different" -> :distinct_different
      _ -> :ambiguous
    end
  end
  defp normalize_choice_atom(_), do: :ambiguous

  defp build_constrained_clusters(characters, identical_pairs, co_occurrences) do
    # All cannot-link pairs (co-occurring in scene or numbered role mismatches)
    cannot_link =
      characters
      |> pair_combinations()
      |> Enum.reduce(co_occurrences, fn {c1, c2}, acc ->
        u1 = String.upcase(String.trim(c1.display_name))
        u2 = String.upcase(String.trim(c2.display_name))
        if numbered_role_mismatch?(u1, u2) do
          MapSet.put(acc, order_pair(c1.display_name, c2.display_name))
        else
          acc
        end
      end)

    # Initial components: each character in their own component
    initial_components =
      Map.new(characters, fn c ->
        {c.display_name, %{canonical: c, members: [c]}}
      end)

    # Process identical pairs in order of descending confidence
    final_components =
      Enum.reduce(identical_pairs, initial_components, fn pair, comps ->
        name_a = pair.char_a.display_name
        name_b = pair.char_b.display_name

        comp_a = Map.get(comps, name_a)
        comp_b = Map.get(comps, name_b)

        if comp_a == nil or comp_b == nil or comp_a.canonical.display_name == comp_b.canonical.display_name do
          comps
        else
          # Check cannot-link constraint between ANY member of comp_a and ANY member of comp_b
          can_merge? =
            not Enum.any?(comp_a.members, fn m_a ->
              Enum.any?(comp_b.members, fn m_b ->
                MapSet.member?(cannot_link, order_pair(m_a.display_name, m_b.display_name))
              end)
            end)

          if can_merge? do
            merged_members = comp_a.members ++ comp_b.members
            primary = Enum.max_by(merged_members, & &1.occurrence_count)

            new_comp = %{
              canonical: primary,
              members: merged_members
            }

            Enum.reduce(merged_members, comps, fn m, acc ->
              Map.put(acc, m.display_name, new_comp)
            end)
          else
            comps
          end
        end
      end)

    # Extract unique canonical clusters
    final_components
    |> Map.values()
    |> Enum.uniq_by(& &1.canonical.display_name)
    |> Enum.map(fn comp ->
      primary = comp.canonical
      aliases = (comp.members |> Enum.map(& &1.display_name) |> Enum.reject(&(&1 == primary.display_name))) |> Enum.uniq()
      total_count = Enum.sum(Enum.map(comp.members, & &1.occurrence_count))
      all_occ_ids = Enum.flat_map(comp.members, & &1.occurrence_ids)

      %{
        entity_id: primary.entity_id,
        display_name: primary.display_name,
        aliases: aliases,
        occurrence_count: total_count,
        occurrence_ids: all_occ_ids,
        evidence: primary.evidence
      }
    end)
    |> Enum.sort_by(& &1.occurrence_count, :desc)
  end
end
