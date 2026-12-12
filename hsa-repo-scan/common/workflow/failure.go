package workflow

type Failure interface {
	Init(context any)
	OnFailure(stepOutputs any, err error)
}
