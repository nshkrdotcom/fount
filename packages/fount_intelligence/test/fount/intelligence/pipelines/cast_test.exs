defmodule Fount.Intelligence.Pipelines.CastTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.{
    Artifact,
    Budget,
    Context,
    Definition,
    InferenceBridge,
    ObserveBridge,
    Runner,
    Stage
  }

  alias Fount.Intelligence.Pipelines.Cast

  test "dense scene packs fit actual Observe context limits without losing candidates" do
    source =
      "INT. LAB - DAY\n\n" <>
        Enum.map_join(1..20, "\n\n", fn i ->
          String.duplicate("A console flickers beside the technician. ", 12) <>
            "\n\nTECHNICIAN #{i}\n" <>
            String.duplicate("The reading changes while we watch the console. ", 12)
        end)

    context = Context.new(source: source)
    assert {:ok, extracted} = Cast.extract_candidates(context, %{}, %{})
    context = %{context | opts: [screenplay: extracted.screenplay]}

    assert {:ok, %{packs: packs}} =
             Cast.pack_candidates(context, %{extract_candidates: extracted}, %{})

    assert length(packs) > 1
    assert Enum.flat_map(packs, & &1.candidates) == extracted.candidates

    for pack <- packs do
      {state, questions} = Cast.to_pack(pack, context)

      assert {:ok, request} =
               ObserveBridge.build_request(
                 pack.id,
                 state,
                 context,
                 pack
               )

      assert {:ok, plan} = Fount.Observe.preflight([request], questions)

      assert hd(plan["states"])["semantic_input_bytes"] + plan["measurement_spec_bytes"] <=
               plan["caps"]["max_context_bytes"]
    end
  end

  test "targeted completion accepts schema-valid unknown delivery for printed text" do
    output = %{
      "role" => "printed",
      "presence" => false,
      "delivery" => "unknown",
      "confidence" => 0.95
    }

    assert :ok = InferenceBridge.validate(nil, output)

    assert :ok =
             InferenceBridge.validate(
               %{items: [%{id: "printed-cue"}]},
               %{"resolutions" => [Map.put(output, "id", "printed-cue")]}
             )

    assert {:error, :invalid_candidate_resolution} =
             InferenceBridge.validate(
               nil,
               Map.put(output, "delivery", "fabricated")
             )
  end

  describe "definition/1" do
    test "constructs valid pipeline definition with 5 stages" do
      defn = Cast.definition()
      assert defn.id == :cast_pipeline
      assert length(defn.stages) == 5

      assert {:ok, sorted} = Runner.topological_sort(defn.stages)
      ids = Enum.map(sorted, & &1.id)

      assert ids == [
               :extract_candidates,
               :pack_candidates,
               :classify_candidates,
               :resolve_candidates,
               :assemble_cast
             ]
    end
  end

  describe "injected decision resolution" do
    @portable_fountain """
    INT. LAB - DAY

    DR. SMITH
    The serum is unstable.

    ALARM SOUND
    Warning, containment failure.

    DR. SMITH
    We must evacuate.
    """

    test "system one decisions alter candidate classification" do
      defn = Cast.definition(target_pack_size: 10)

      # Injected mock System One that classifies ALARM SOUND as printed/sound direction
      mock_system_one = fn state, _questions ->
        candidate_decisions =
          Map.new(state.candidates, fn c ->
            role =
              if c.text == "ALARM SOUND" do
                %{
                  choice: :printed,
                  confidence: 0.96,
                  probabilities: %{printed: 0.96, speech: 0.04}
                }
              else
                %{
                  choice: :speech,
                  confidence: 0.98,
                  probabilities: %{speech: 0.98, printed: 0.02}
                }
              end

            {c.id,
             %{
               "role" => role,
               "physical" => %{noul: 0.99},
               "delivery" => %{choice: :direct, confidence: 0.99, probabilities: %{direct: 0.99}}
             }}
          end)

        {:ok, state, %{candidate_decisions: candidate_decisions}}
      end

      ctx = Context.new(source: @portable_fountain, services: %{system_one: mock_system_one})

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      assemble_data = final_ctx.artifacts[:assemble_cast].data

      # "ALARM SOUND" without colon should be classified as printed document via model decision!
      printed_names = Enum.map(assemble_data.printed_documents, & &1.text)
      assert "ALARM SOUND" in printed_names

      # Only DR. SMITH should be a canonical character
      char_names = Enum.map(assemble_data.characters, & &1.display_name)
      assert "DR. SMITH" in char_names
      refute "ALARM SOUND" in char_names
    end

    @multi_cue_fountain """
    INT. LOADING DOCK - NIGHT

    EVAN
    Check the door lock.

    WORK ORDER
    Order 441 - Do Not Enter.

    MIRA (O.S.)
    I can hear footsteps outside.

    MIRA
    Never mind, it was the wind.
    """

    test "multi-cue pack returns distinct decisions per cue ID, handles O.S. presence, and flags omitted cue as unresolved" do
      defn = Cast.definition(target_pack_size: 10)

      # System One mock that evaluates candidate cues with candidate-specific decisions,
      # but OMITS the decision for the second MIRA cue.
      mock_system_one = fn state, _questions ->
        evan_cand = Enum.find(state.candidates, &(&1.text == "EVAN"))
        work_order_cand = Enum.find(state.candidates, &(&1.text == "WORK ORDER"))
        mira_os_cand = Enum.find(state.candidates, &(&1.text == "MIRA" and &1.ext == "(O.S.)"))

        _mira_norm_cand =
          Enum.find(state.candidates, &(&1.text == "MIRA" and &1.ext in [nil, ""]))

        # Build candidate-specific decision map
        candidate_decisions = %{}

        candidate_decisions =
          if evan_cand do
            Map.put(candidate_decisions, evan_cand.id, %{
              "role" => %{
                choice: :speech,
                confidence: 0.99,
                probabilities: %{speech: 0.99, printed: 0.01}
              },
              "physical" => %{noul: 0.95},
              "delivery" => %{choice: :direct, confidence: 0.98, probabilities: %{direct: 0.98}}
            })
          else
            candidate_decisions
          end

        candidate_decisions =
          if work_order_cand do
            Map.put(candidate_decisions, work_order_cand.id, %{
              "role" => %{
                choice: :printed,
                confidence: 0.97,
                probabilities: %{printed: 0.97, speech: 0.03}
              },
              "physical" => %{noul: 0.10},
              "delivery" => %{choice: :direct, confidence: 0.90, probabilities: %{direct: 0.90}}
            })
          else
            candidate_decisions
          end

        candidate_decisions =
          if mira_os_cand do
            Map.put(candidate_decisions, mira_os_cand.id, %{
              "role" => %{
                choice: :speech,
                confidence: 0.98,
                probabilities: %{speech: 0.98, printed: 0.02}
              },
              # O.S. cue: physical presence is CONFIDENTLY NO (noul 0.05),
              # which is valid O.S. dialogue, NOT uncertainty!
              "physical" => %{noul: 0.05},
              "delivery" => %{
                choice: :off_screen,
                confidence: 0.95,
                probabilities: %{off_screen: 0.95}
              }
            })
          else
            candidate_decisions
          end

        # NOTE: mira_norm_cand is INTENTIONALLY OMITTED from decisions!
        {:ok, state, %{candidate_decisions: candidate_decisions}}
      end

      ctx =
        Context.new(
          source: @multi_cue_fountain,
          services: %{
            system_one: mock_system_one,
            inference: fn _, _ -> {:error, :unresolved_fixture_candidate} end
          }
        )

      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      assemble_art = final_ctx.artifacts[:assemble_cast]
      result = assemble_art.data

      # 1. Candidate decisions are attached by exact candidate ID:
      # EVAN is classified as speech
      assert Enum.any?(result.characters, &(&1.display_name == "EVAN"))

      # WORK ORDER is classified as printed text, NOT a speaker
      assert Enum.any?(result.printed_documents, &(&1.text == "WORK ORDER"))
      refute Enum.any?(result.characters, &(&1.display_name == "WORK ORDER"))

      # MIRA (O.S.) is classified as speech with presence: false, delivery: off_screen
      mira_os_occ = Enum.find(result.occurrences, &(&1.extension == "(O.S.)"))
      assert mira_os_occ != nil
      assert mira_os_occ.role == :speaker
      assert mira_os_occ.presence == false
      assert mira_os_occ.delivery == :off_screen

      # 2. Omitted cue (second MIRA) must NOT silently default to speaker:
      # It must be recorded in unresolved with reason :unassessed_candidate
      candidates = final_ctx.artifacts[:extract_candidates].data.candidates
      omitted_cand = Enum.find(candidates, &(&1.text == "MIRA" and &1.extension in [nil, ""]))
      assert omitted_cand != nil

      assert result.coverage.complete == false

      assert Enum.any?(result.unresolved, fn unres ->
               unres.candidate_id == omitted_cand.id and
                 unres.reason in [:unassessed_candidate, :missing_decision]
             end)
    end

    test "invalid or ambiguous inference override remains unresolved and marks coverage incomplete" do
      candidate = %{id: "cand-1", text: "OFFICER", extension: nil, scene_ordinal: 1}

      decisions_map = %{
        "cand-1" => %{
          "role" => %{outcome: :escalate, answer: %{choice: "speech"}}
        }
      }

      # Inference returned ambiguous override
      inputs = %{
        extract_candidates: %{candidates: [candidate]},
        classify_candidates: %{decisions: decisions_map},
        resolve_candidates: %{
          resolved: [
            %{item: candidate, output: %{"role" => "ambiguous"}}
          ],
          unresolvable: []
        }
      }

      assert {:ok, result} = Cast.assemble_cast(%{}, inputs, %{})
      assert result.coverage.complete == false
      assert Enum.empty?(result.characters)
      assert length(result.unresolved) == 1
      assert hd(result.unresolved).reason in [:unsupported_role_override, :ambiguous_role]
    end

    test "inference presence and delivery overrides are applied to speaker occurrences" do
      candidate = %{
        id: "cand-2",
        text: "PILOT",
        extension: nil,
        scene_ordinal: 1,
        scene_id: "s1",
        evidence: [],
        dual: nil
      }

      decisions_map = %{
        "cand-2" => %{
          "role" => %{outcome: :review, answer: %{choice: "speech"}}
        }
      }

      inputs = %{
        extract_candidates: %{candidates: [candidate]},
        classify_candidates: %{decisions: decisions_map},
        resolve_candidates: %{
          resolved: [
            %{
              item: candidate,
              output: %{"role" => "speech", "presence" => false, "delivery" => "filtered"}
            }
          ],
          unresolvable: []
        }
      }

      assert {:ok, result} = Cast.assemble_cast(%{}, inputs, %{})
      assert length(result.occurrences) == 1
      occ = hd(result.occurrences)
      assert occ.presence == false
      assert occ.delivery == :filtered
    end

    test "pack candidates contain bounded source context including heading and dialogue" do
      ctx = Context.new(source: @multi_cue_fountain)
      assert {:ok, ext_res} = Cast.extract_candidates(ctx, %{}, %{})
      assert {:ok, pack_res} = Cast.pack_candidates(ctx, %{extract_candidates: ext_res}, %{})

      pack = hd(pack_res.packs)
      assert is_list(pack.candidates)
      c = hd(pack.candidates)
      assert Map.has_key?(c, :scene_heading)
      assert Map.has_key?(c, :dialogue)
      assert c.scene_heading != nil or c.dialogue != nil
    end

    test "role-only decisions leave presence nil and coverage incomplete" do
      candidate = %{
        id: "cand-role-only",
        text: "DOCTOR",
        extension: nil,
        scene_ordinal: 1,
        scene_id: "s1",
        evidence: [],
        dual: nil
      }

      decisions_map = %{
        "cand-role-only" => %{
          "role" => %{outcome: :act, answer: %{choice: "speech"}}
        }
      }

      inputs = %{
        extract_candidates: %{candidates: [candidate]},
        classify_candidates: %{decisions: decisions_map},
        resolve_candidates: %{resolved: [], unresolvable: []}
      }

      assert {:ok, result} = Cast.assemble_cast(%{}, inputs, %{})
      assert result.coverage.complete == false
      assert length(result.occurrences) == 1
      occ = hd(result.occurrences)
      assert occ.presence == nil
    end

    test "affirmative physical evidence overrides O.S. extension" do
      candidate = %{
        id: "cand-os",
        text: "VOICE",
        extension: "(O.S.)",
        scene_ordinal: 1,
        scene_id: "s1",
        evidence: [],
        dual: nil
      }

      decisions_map = %{
        "cand-os" => %{
          "role" => %{outcome: :act, answer: %{choice: "speech"}},
          "physical" => %{outcome: :confident_yes, answer: %{choice: true, noul: 0.95}},
          "delivery" => %{outcome: :act, answer: %{choice: "direct"}}
        }
      }

      inputs = %{
        extract_candidates: %{candidates: [candidate]},
        classify_candidates: %{decisions: decisions_map},
        resolve_candidates: %{resolved: [], unresolvable: []}
      }

      assert {:ok, result} = Cast.assemble_cast(%{}, inputs, %{})
      assert length(result.occurrences) == 1
      occ = hd(result.occurrences)
      assert occ.presence == true
      assert occ.delivery == :direct
      assert result.coverage.complete == true
    end

    test "cross-pack foreign candidate injection is rejected by runner" do
      alice_cand = %{id: "alice-1", text: "ALICE", extension: nil}

      alice_pack = %{
        id: "pack-alice",
        candidates: [alice_cand],
        state: %{candidates: [alice_cand]},
        questions: []
      }

      mock_system_one = fn _state, _q ->
        {:ok,
         %{
           candidate_decisions: %{
             "bob-1" => %{"role" => %{choice: :speech, confidence: 0.99}},
             "alice-1" => %{"role" => %{choice: :speech, confidence: 0.99}}
           }
         }}
      end

      defn =
        Definition.new!(
          id: :test_pipeline,
          version: 1,
          stages: [
            Stage.new!(
              id: :packs,
              type: :deterministic,
              handler: fn _ctx, _in, _cfg -> {:ok, %{packs: [alice_pack]}} end
            ),
            Stage.new!(
              id: :classify,
              type: :system_one_pack,
              depends_on: [:packs],
              handler: fn _ctx, _in, _cfg -> {:ok, %{}} end,
              config: %{}
            )
          ]
        )

      ctx = Context.new(source: "TEST", services: %{system_one: mock_system_one})
      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      decisions = final_ctx.artifacts[:classify].data.decisions

      assert Map.has_key?(decisions, "alice-1")
      refute Map.has_key?(decisions, "bob-1")
    end

    test "missing services return error before budget admission with zero allowance" do
      cand = %{id: "c-1", text: "CHRIS", extension: nil}
      pack = %{id: "p-1", candidates: [cand], state: %{candidates: [cand]}, questions: []}

      defn =
        Definition.new!(
          id: :test_pipeline,
          version: 1,
          stages: [
            Stage.new!(
              id: :packs,
              type: :deterministic,
              handler: fn _ctx, _in, _cfg -> {:ok, %{packs: [pack]}} end
            ),
            Stage.new!(
              id: :classify,
              type: :system_one_pack,
              depends_on: [:packs],
              handler: fn _ctx, _in, _cfg -> {:ok, %{}} end,
              config: %{}
            )
          ]
        )

      zero_budget = Budget.new(0.0)
      ctx = Context.new(source: "TEST", services: %{}, budget: zero_budget)

      assert {:error, {:stage_failed, :classify, {:missing_service, :system_one}}, _} =
               Runner.run(defn, ctx)
    end

    test "failed inference dispatches retain unknown exposure in budget" do
      cand = %{id: "cand-err", text: "FAILING", extension: nil}

      failing_client = fn _item, _cfg ->
        {:error, :simulated_network_failure}
      end

      defn =
        Definition.new!(
          id: :test_pipeline,
          version: 1,
          stages: [
            Stage.new!(
              id: :escalated,
              type: :deterministic,
              handler: fn _ctx, _in, _cfg -> {:ok, %{escalated: [cand]}} end
            ),
            Stage.new!(
              id: :inference,
              type: :inference_targeted,
              depends_on: [:escalated],
              handler: fn _ctx, _in, _cfg -> {:ok, %{}} end,
              config: %{}
            )
          ]
        )

      ctx = Context.new(source: "TEST", services: %{inference: failing_client})
      assert {:ok, final_ctx} = Runner.run(defn, ctx)
      assert final_ctx.budget.unknown_exposure > 0.0
      assert final_ctx.budget.exposure_state == :unknown
    end
  end

  describe "prose extraction precision and numbered roles" do
    test "extracts numbered roles with numeric qualifiers preserved in quote and text" do
      source = """
      INT. HALLWAY - NIGHT

      GUARD #1 and GUARD #2 stand watch by the door.
      """

      {:ok, doc} = Fount.parse(source)
      screenplay = Fount.Screenplay.from_document(doc)
      ctx = Context.new(source: source, opts: [screenplay: screenplay])

      assert {:ok, result} = Cast.extract_candidates(ctx, %{}, %{include_prose: true})

      prose_cands = Enum.filter(result.candidates, &(&1.kind == :prose))
      quotes = Enum.map(prose_cands, & &1.evidence.quote)

      assert "GUARD #1" in quotes
      assert "GUARD #2" in quotes

      texts = Enum.map(prose_cands, & &1.text)
      assert "GUARD #1" in texts
      assert "GUARD #2" in texts

      # Verify each candidate has distinct, disjoint byte offsets
      [g1, g2] = Enum.filter(prose_cands, &String.starts_with?(&1.text, "GUARD"))
      assert g1.evidence.byte_start != g2.evidence.byte_start

      assert g1.evidence.byte_end <= g2.evidence.byte_start or
               g2.evidence.byte_end <= g1.evidence.byte_start
    end
  end

  describe "Phase 5: Demolition of static role lists in cast" do
    test "treats generic roles uniformly without vocabulary whitelists" do
      cand_guard_1 = %{
        id: "g1",
        text: "GUARD",
        extension: nil,
        scene_ordinal: 1,
        scene_id: "s1",
        evidence: %{},
        dual: nil
      }

      cand_guard_2 = %{
        id: "g2",
        text: "GUARD",
        extension: nil,
        scene_ordinal: 2,
        scene_id: "s2",
        evidence: %{},
        dual: nil
      }

      cand_doc_1 = %{
        id: "d1",
        text: "DOCTOR",
        extension: nil,
        scene_ordinal: 1,
        scene_id: "s1",
        evidence: %{},
        dual: nil
      }

      cand_doc_2 = %{
        id: "d2",
        text: "DOCTOR",
        extension: nil,
        scene_ordinal: 2,
        scene_id: "s2",
        evidence: %{},
        dual: nil
      }

      decisions_map = %{
        "g1" => %{
          "role" => %{outcome: :act, answer: %{choice: "speech"}},
          "physical" => %{outcome: :confident_yes, answer: %{choice: true, noul: 0.95}},
          "delivery" => %{outcome: :act, answer: %{choice: "direct"}}
        },
        "g2" => %{
          "role" => %{outcome: :act, answer: %{choice: "speech"}},
          "physical" => %{outcome: :confident_yes, answer: %{choice: true, noul: 0.95}},
          "delivery" => %{outcome: :act, answer: %{choice: "direct"}}
        },
        "d1" => %{
          "role" => %{outcome: :act, answer: %{choice: "speech"}},
          "physical" => %{outcome: :confident_yes, answer: %{choice: true, noul: 0.95}},
          "delivery" => %{outcome: :act, answer: %{choice: "direct"}}
        },
        "d2" => %{
          "role" => %{outcome: :act, answer: %{choice: "speech"}},
          "physical" => %{outcome: :confident_yes, answer: %{choice: true, noul: 0.95}},
          "delivery" => %{outcome: :act, answer: %{choice: "direct"}}
        }
      }

      inputs = %{
        extract_candidates: %{candidates: [cand_guard_1, cand_guard_2, cand_doc_1, cand_doc_2]},
        classify_candidates: %{decisions: decisions_map},
        resolve_candidates: %{resolved: [], unresolvable: []}
      }

      assert {:ok, result} = Cast.assemble_cast(%{}, inputs, %{})

      guard_chars = Enum.filter(result.characters, &(&1.display_name == "GUARD"))
      doctor_chars = Enum.filter(result.characters, &(&1.display_name == "DOCTOR"))

      # GUARD must not be treated differently than DOCTOR
      assert length(guard_chars) == 2
      assert length(doctor_chars) == 2
      assert length(Enum.uniq_by(result.characters, & &1.entity_id)) == 4
      assert Enum.all?(result.characters, &(&1.occurrence_count == 1))
      assert hd(guard_chars).occurrence_count == hd(doctor_chars).occurrence_count
    end
  end
end
