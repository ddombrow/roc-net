import Host

## Tasks without a scheduler: `spawn!` runs the closure at once. Its result
## goes through the host as a boxed closure (`Host.stash!`), and `join!`
## gets it back (`Host.fetch!`), as in roc-net's Task.
Task := [].{
	Handle(ok, err) :: U64.{
		join! : Handle(ok, err) => Try(ok, [Cancelled, ..err])
		join! = |Handle.(id)| {
			thunk = Box.unbox(Host.fetch!(id))
			match thunk() {
				Ok(value) => Ok(value)
				Err(err) => Err(err)
			}
		}
	}

	spawn! : (() => Try(ok, [Cancelled, ..err])) => Try(Handle(ok, err), [TaskLimitReached])
	spawn! = |task!| {
		result = task!()
		Ok(Handle.(Host.stash!(Box.box(|| result))))
	}
}
