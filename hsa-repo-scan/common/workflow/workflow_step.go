package workflow

type StepsV2 interface {
	Step
	ExecuteV2(stepOutputs any) (any, error)
}
