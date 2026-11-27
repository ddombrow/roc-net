import Host

Out := [].{
	line! : Str => {}
	line! = |text| Host.line!(text)

	## False, but the compiler can't know that.
	always_false! : {} => Bool
	always_false! = |{}| Host.always_false!({})
}
