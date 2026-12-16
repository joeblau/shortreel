#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/shortreel-transactions.XXXXXX")
trap 'rm -rf "$build_dir"' EXIT
sources=(SemanticIf/Sources/SemanticIf/{SemanticIfPrompt,SemanticIfScoring}.swift
  PhoneRunnerShared/PhoneRunnerProtocol.swift
  ShortReel/Services/DevicePrompts/PhoneGroupRun.swift
  ShortReel/Services/DevicePrompts/{PhoneAppIntrospector,PhoneInteractionDecision,PhoneInteractionPlanner,CodexPhoneStream,PhoneNavigation,PhoneThoughtLog}.swift
  ShortReel/Services/PhoneScreenCapture/{PhoneScreenSource,PhoneScreenFrameEncoder,PhoneScreenCaptureService}.swift
  ShortReel/Views/{PhoneSpeechInput,PhonePreviewInput}.swift
  ShortReel/Services/DevicePrompts/PhoneSemanticDecision.swift
  ShortReel/Services/DevicePrompts/{PhonePlannerResponse,PhonePlannerContext,PhoneVisionProvider,PhonePlannerProcess,CodexPhonePlanner,ClaudePhonePlanner}.swift
  ShortReel/Services/DevicePrompts/{WarmUpScript,PhonePlaybackTracker,PhoneSubmissionGuard,PhoneSubmissionCheckpoint,DevicePromptPlan,DevicePromptPlanner,DeviceWorkflow,PhoneVisionTypes,PhoneTransaction,PhoneVisualRunner,WarmUpStateTree,WarmUpAccountClassifier,WarmUpFailureClassifier,DeviceRunJournal,DevicePromptSession,HomeScreenRemovalGuard}.swift
  ShortReel/Services/DevicePrompts/{PhoneWatchChecks,PhoneViewingRun,PhoneInteractionIndex,SocialActionLibrary,WarmUpPlaybook}.swift ShortReel/Services/DeviceHost.swift ShortReel/Models/*.swift
  ShortReel/Services/AndroidUSB.swift Tests/TransactionTestSupport.swift)
suites=(AndroidUSBTests PhonePreviewInputTests CodexPhonePlannerTests ClaudePhonePlannerTests PhoneAppIntrospectorTests PhoneSemanticDecisionTests PhoneScreenSignalTests PhoneVisualRunnerTests PhoneWatchFlowTests DevicePromptSessionTests DeviceWorkflowTests
  PhoneGroupRunTests PhoneNavigationTests PhoneInteractionPlannerTests PhoneFastLoopTests PhoneFrameSchedulingTests
  PhoneMotionGuardTests PhoneSpeechInputTests WarmUpAccountClassifierTests WarmUpTasksContractTests)
if (( $# )); then suites=("$@"); fi
for suite in "${suites[@]}"; do
  swiftc -swift-version 6 "${sources[@]}" "Tests/$suite.swift" -o "$build_dir/$suite"
  if [[ "$suite" == PhoneScreenCaptureTests ]]; then
    "$build_dir/$suite" --synthetic-only
  else
    "$build_dir/$suite"
  fi
done
