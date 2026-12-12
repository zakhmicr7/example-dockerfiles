package workflow

type Step interface {
	GetName() string
	CanExecute() bool
	Init(context any)
	GetSubSteps() []Step
	BreakExecutionOnError() bool
	Execute(previousInput any) (any, error)
}
