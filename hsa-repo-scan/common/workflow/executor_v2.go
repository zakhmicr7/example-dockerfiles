package workflow

import (
	"time"

	"github.com/rs/zerolog/log"
)

type WorkflowV2 struct {
	steps        []StepsV2
	failureSteps map[string]Failure
}

func (w WorkflowV2) Step(step StepsV2) WorkflowV2 {
	w.steps = append(w.steps, step)
	return w
}

func (w WorkflowV2) OnFailure(stepName string, handler Failure) WorkflowV2 {
	if w.failureSteps == nil {
		w.failureSteps = make(map[string]Failure)
	}
	w.failureSteps[stepName] = handler
	return w
}

func (w WorkflowV2) ExecuteV2(context any) (any, error) {
	var output any
	var err error

	stepOutputs := make(map[string]any)

	for _, step := range w.steps {
		step.Init(context)
		if !step.CanExecute() {
			log.Info().Str("step", step.GetName()).Msg("step skipped")
			continue
		}

		contextLogger := log.With().Str("step", step.GetName()).Logger()
		contextLogger.Info().Msg("step execution started")
		startTime := time.Now()

		output, err = step.ExecuteV2(stepOutputs)

		if err != nil {
			contextLogger.Error().Err(err).Msg("step execution failed")

			if handler := w.failureSteps[step.GetName()]; handler != nil {
				handler.Init(context)
				handler.OnFailure(stepOutputs, err)
			}

			subSteps := step.GetSubSteps()
			if len(subSteps) == 0 {
				return nil, err
			}
			subStepOutput := output
			for _, subStep := range subSteps {
				contextLogger.Info().Str("substep", subStep.GetName()).Msg("substep execution started")
				subStep.Init(context)
				if !subStep.CanExecute() {
					continue
				}
				output, err = subStep.Execute(subStepOutput)
				if subStep.BreakExecutionOnError() && err != nil {
					return nil, err
				}
				subStepOutput = output
				contextLogger.Info().Str("substep", subStep.GetName()).Msg("substep execution completed")
			}
		}

		stepOutputs[step.GetName()] = output

		contextLogger.Trace().Dur("duration", time.Since(startTime)).Msg("step execution time")
		contextLogger.Info().Msg("step execution completed")
	}

	return output, nil
}
