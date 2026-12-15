# Using several iPhones in ShortReel

1. Open a phone’s **Agent** tab and choose **Select Phones**. The Devices toolbar opens the same panel.
2. Select the phones in the panel or gallery, or choose **Select Ready**. Each phone with exactly one active assigned persona uses it by default. Check the persona beside each phone. Choose a different persona or **No persona** when needed. **Set personas for selection** applies one choice to all selected phones. These choices leave saved device assignments unchanged.
3. Type one objective, such as “Open Maps and find a route to the museum that fits your persona. Explain the choice.” With a persona on every ready phone, **Use each persona’s interests** drafts an objective for you to edit. The shortcut does not send it.
4. Check the count and choose **Run on … Phones**. Each ready phone makes its own decisions using its screen and persona. If you leave the activity open to the persona, the planner is asked to choose one relevant read-only activity, verify the result and explain its choice.

Open an individual phone’s status row to inspect its agent. Expand the step count for actions, evidence and performance. The red stop control affects one phone. **Group Run** returns to the active group. **Stop Group** stops only requests still running from that group. Closing the inspector leaves active requests running. To give phones different tasks, use their individual **Agent** panels. Each phone has its own queue.

Use **Settings → Phone Screen** in the phone inspector to manage its live view. If the card says **Screen access needed**, choose **Allow Screen Access** or **Camera Settings** there. macOS treats the USB screen feed as a camera input. Bluetooth can stay connected while video access is unavailable.

Before a group run, check each card against **Settings → General → About → Name** on its iPhone. ShortReel refreshes the card name when it can match the trusted USB phone by hardware identity. Persona assignments stay with the same hardware. If a name or preview is wrong, pause automation and refresh the devices.

With the phones idle, select one card at a time and choose **Settings → Connection → Test Pointer**. Watch both physical phones. “Sent” means ShortReel sent the movement commands. Continue only if the pointer moved on the selected phone alone.

In the iPhone’s **Settings → Accessibility → Touch → AssistiveTouch → Devices**, check the paired device’s button assignments. Use the primary button for taps. For button 2, choose **Open Menu** with Home present in the menu, or **Home** if offered. A direct Home mapping skips a menu round trip but cannot open the menu on demand. Confirm the assignment before testing. Open a harmless screen such as Settings with the menu closed, then use **Settings → Connection → AssistiveTouch → Test Button 2** in ShortReel. Look at the selected phone and its preview. If the menu is visible only on the phone, the visual controller cannot locate Home inside it. Try a direct Home assignment if available. ShortReel never remaps buttons itself.

Try **Go home**, **Go back**, **Open the App Switcher**, **Open Spotlight**, **Open TikTok** or **Open TikTok and describe the current screen**. The Agent needs a paired Bluetooth input connection and a verified USB screen. A USB-only runner cannot drive Agent input. Existing workflows and diagnostics keep their own transports.

- A busy phone, an unverified screen, a paused queue or an outstanding review prevents a group request from starting on that phone. Skipped requests do not run later.
- Interactive requests use the selected Codex or Claude planner. When used, that planner receives the goal, relevant images and available screen evidence for that phone. The planner menu describes the provider.
- With two identical iPhone names and opaque USB capture IDs, automatic matching stops. Use distinct phone names or choose the correct screen in each phone’s settings. A known conflicting physical ID or an already owned screen cannot be selected.

## Voice instructions and corrections

Open one phone’s **Agent** tab. Select the microphone, allow microphone and speech recognition access if prompted, and speak. Use the checkmark to finish and send, or press Escape or × to cancel. If the recognizer finalizes the utterance on its own, that also sends it. The microphone requires on-device recognition for your Mac’s language. A partial transcript is only a preview. ShortReel sends the final text to the selected planner when a model decision is needed.

Try “I want you to open up uh TikTok and find six videos that match your persona.” The navigation controller can handle the first clause locally and hand the full request back to the same phone and persona. Ambiguous instructions, negations and corrections go to the planner.

During an interactive run, select the microphone on that phone to revise its task. For example, say “Actually, focus on hiking videos.” The revision supersedes any outstanding suggestion. ShortReel checks the effect of an input already sent before deciding what to do next. Other phones continue independently. Leaving the inspector or changing the target cancels dictation. A late transcript cannot steer another queued task.

## Using a persona

Open **Personas → +**. Enter a **Category** such as *Budget-conscious commuter* and choose **Add Persona**. That's the only required field. **Preferred device** is optional. You can use the same persona across apps and phones.

If **Add Persona** still shows **Network** or **Handle**, check which copy of ShortReel is running. To open the local signed build with the Bluetooth routing checks, finish any active runs, quit ShortReel with ⌘Q and run this command from the repository root.

```sh
open "$PWD/apple/build/Realtime/ShortReel.app"
```

You can write the **Task profile** yourself or paste rough notes and choose **Reframe**. If the category is blank, Reframe suggests one. It sends the category and notes to the selected Codex or Claude planner. When the notes are empty, it uses the current profile instead. Check the suggested demographics, background, interests, priorities and voice. If a question appears, you can clarify your notes and try again. **Use Profile** applies the suggestion. **Discard** leaves the existing profile intact.

Choose a persona in **Agent** or **Select Phones**. For example, use the commuter persona with the request “Compare two routes to the museum and explain which one fits best.” The category and task profile guide choices within the request. The task keeps the profile it started with. Raw notes and saved account fields are excluded. Choose **No persona** for a task without that context.

## Reference and implementation

The local Skydive 26.1214.1002552 bundle links ScreenCaptureKit and imports accessibility observation and input APIs. Its class metadata includes `EngineCapture`, `DisplayFrameFence`, `UIElementTreeInvalidationMonitor`, `DesktopInput.Target` and `AgentCursorView`. These are clues about capture, detecting changes, input targeting and feedback. Static metadata does not establish scheduling policy, exact thresholds or measured latency.

Each phone owns a session, capture stream, queue, planner and action history. The Agent pins the Bluetooth connection, trusted USB phone and capture generation for the duration of a run. A group shares the goal and carries each phone’s selected persona. ShortReel observes the USB preview and optical character recognition (OCR) results. Agent commands use the Bluetooth HID pointer and keyboard provided by the paired AssistiveTouch device. A connection or capture generation change ends the run. An uncertain dispatched input keeps its review checkpoint.

Discovery is shared across the gallery. Each capture stream keeps its newest pending preview. While the Agent is active, a per-phone scheduler prepares up to four large visual changes or two smaller updates per second, skipping static screens. An explicit frame request takes priority. The planner receives only the selected observations. A slow OCR request cannot queue more OCR work for that phone. Every runner retains its local port through shutdown, and a retry uses the latest attached-phone inventory.

### How an Agent turn works

1. Capture runs at up to 30 fps during Agent runs and about 10 fps when idle, subject to the USB source and rendering capacity. OCR has a 250 ms budget. Late OCR results cannot attach to a new frame.
2. Recognized launch and system navigation goals use a per-run Swift actor. It uses visible evidence such as the About page’s label group, an open menu with Home or a grid of aligned app labels. When geometry is uncertain, it asks the model to ground the next action on that frame. The launch controller reuses commands from the workflow launch states. On completion of a navigation prefix, the model gets the full objective with its original persona. For general tasks, planner preparation overlaps OCR.
3. Incoming previews can invalidate an outstanding decision. During sustained motion with stable, detailed top and bottom controls, a tap on an unchanged toolbar can proceed after a fresh target check. Changes to those controls, abrupt cuts, and actions awaiting verification still require a new decision. Before dispatch the runner also checks the source, frame age and the area around the proposed tap. The runner writes a checkpoint before sending one action. A failed repeated tap can trigger one replan. An uncertain button press is observed again without toggling the menu. Navigation has finite visit limits.
4. Capture requires a frame newer than input completion. Two similar samples can end the wait after 100 ms if the screen changed or 230 ms if it looks unchanged. Once a fresh frame exists, ShortReel waits at most until 400 ms after dispatch completion for more samples. A missing fresh frame still triggers the normal capture timeout. The next turn verifies the effect before the Agent acts again.

Codex keeps one ephemeral, read-only app-server thread per phone for up to eight model turns. ShortReel checks the thread permissions and disables shell, apps, hooks, plugins and other tools. The CLI app-server uses its normal configuration loading, unlike the isolated one-shot command. The planner falls back to `codex exec` if the streaming protocol is unsupported at startup, before sending any screenshots. A turn already sent is never retried through that fallback. Claude reuses a streaming process for up to three turns.

A completed Codex final answer can be checked and dispatched while the CLI finishes its turn. The next request waits for successful completion. Deltas and commentary cannot dispatch input. A message with no phase waits for completion as well. The stream matches the thread, turn and frame, then the runner checks device identity, Bluetooth connection, screen freshness and target again. A new run, source, provider, model or superseded decision discards the old context.

## Local checks without phone input

From the repository root, the following commands exercise the group and runner lifecycle with synthetic phones. No phone or model session is needed.

```sh
cd apple
SHORTREEL_TEST_TIMING=1 bash Tests/run-transactions.sh PhoneNavigationTests
bash Tests/run-transactions.sh PhoneSpeechInputTests PhoneMotionGuardTests PhoneFrameSchedulingTests
bash Tests/run-transactions.sh PhoneGroupRunTests DevicePromptSessionTests PhoneAppIntrospectorTests
bash Tests/run-transactions.sh PersonaPersistenceTests WarmUpConfigurationTests DeviceWorkflowTests
SHORTREEL_TEST_TIMING=1 bash Tests/run-transactions.sh PhoneInteractionPlannerTests
test_dir=$(mktemp -d)
swiftc -swift-version 6 ShortReel/Services/PersonalityGenerator.swift \
  Tests/PersonalityGeneratorTests.swift -o "$test_dir/persona-reframe"
"$test_dir/persona-reframe"
swiftc -swift-version 6 ShortReel/Services/DevicePrompts/PhonePlannerProcess.swift \
  Tests/PhonePlannerProcessTests.swift -o "$test_dir/planner-process"
"$test_dir/planner-process"
swiftc -swift-version 6 PhoneRunnerShared/PhoneRunnerProtocol.swift \
  ShortReel/Services/PhoneRunner/{RunnerClient,RunnerSupervisor,RunnerCoordinator}.swift \
  Tests/RunnerCoordinatorTests.swift -o "$test_dir/runner-coordinator"
"$test_dir/runner-coordinator"
```

### Synthetic timing results

Medians of three local runs, in seconds. The test executable acts as both CLIs with a 100 ms process startup delay. Screen evidence takes a simulated 80 ms per observation. The four-phone test exercises independent sessions, temporary journals, one distinct tap per phone, a simulated 150 ms post-input capture and a verification turn.

| Mock provider | Four phones sequentially | Four phones together | Three turns with startup after inspection | Three turns with startup during inspection |
| --- | ---: | ---: | ---: | ---: |
| Codex | 1.568 | 0.426 | 0.639 | 0.300 |
| Claude | 1.508 | 0.417 | 0.626 | 0.299 |

The three-turn test measures the planner alone on one synthetic phone. Its baseline starts a fresh process after each inspection. The optimized path also reuses the corresponding Codex or Claude process. These numbers measure local coordination and exclude real model inference, network delays, live OCR, physical phones and Skydive.

For hardware comparisons, use **Run performance** in each Agent transcript. Compare time to first dispatch, first successful verification and total elapsed time for the same goal and starting screen, first alone and then in a group. Model wait time excludes startup that overlapped evidence collection.

## Comparing ShortReel and Skydive

The command above for PhoneNavigationTests measures both the original model-only decision path and the new local navigation path in the same Swift runner. Each successful trial starts on a simulated Settings About screen, opens the menu, selects Home, taps a labeled icon and verifies the foreground app. Both paths use generated frames, supplied OCR boxes, 10 ms per capture and 50 ms per simulated model turn. The baseline model always chooses correctly. The four-phone run starts four separate sessions concurrently. These measurements exclude real USB, hardware input, OCR computation, inference and Skydive.

Outside the timed loop, the navigation tests also draw three artificial screens and run Apple Vision OCR over them. This checks recognition of the About page, menu and Home grid without inspecting a connected iPhone.

Final local development run on 2026-12-15, in milliseconds per simulated phone. Each row used ten trials. Results reflect the development machine’s load. The four-phone figures pool the individual times of 40 phones across ten concurrent groups.

| Path | Simultaneous phones | Verified launches | Model calls per launch | First verified p50 | End p50 | End p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Model only | 1 | 10/10 | 4 | 129 | 264 | 288 |
| Local navigation and model | 1 | 10/10 | 1 | 29 | 111 | 154 |
| Model only | 4 | 40/40 | 4 | 135 | 275 | 345 |
| Local navigation and model | 4 | 40/40 | 1 | 32 | 116 | 143 |

For an actual paired trial, use Tests/NavigationBenchmark.html on an isolated desktop and on a test iPhone with identical visible content. It has no external resources or storage. Keep the browser window narrow on the Mac. Run the same prompt from each of Library, Reading tips and Amber notebook.

> Choose Begin, open the Blue notebook in Library and select Harbor. Stop at the result.

Use a fresh task for each trial. Alternate which engine goes first. Match the model where possible, document any differences and keep cold and warm trials separate. Use the same 60-second limit per run. Count a wrong selection, timeout, intervention, wrong-device input or unverified completion as a failure. Measure the elapsed time from submitting the task to verified completion or termination. Measure the first verified visible change from submission as well. The page also reports interaction time after Begin, which excludes startup. Keep those times separate from end-to-end measurements. Repeat the same single-phone trials with several active phones to measure concurrency overhead separately.

Use only timing and outcome data with the following CSV header. Use the exact engine names Skydive and ShortReel, a common objective label, the same start label and matching trial numbers. Use 0 or 1 for the two flags. Leave first_verified_ms blank when no input was verified.

```csv
engine,objective,start,trial,completed,elapsed_ms,first_verified_ms,wrong_device
```

```sh
cd apple
python3 Tests/compare-agent-runs.py --self-test
python3 Tests/compare-agent-runs.py /path/to/local-trials.csv
```

The comparison rejects unmatched trials. Completion rates include failures. Latency percentiles compare only pairs where both engines succeeded. The fixture checks shared interface navigation. Use native app launch trials separately for iPhone-specific AssistiveTouch behavior. No live Skydive measurements were collected during development.
