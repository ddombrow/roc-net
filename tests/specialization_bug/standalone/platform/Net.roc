import Host
import IOErr

## Pretend sockets, shaped like roc-net's Tcp module.
Net := [].{
	Listener :: Host.Socket.{
		accept! : Listener => Try(Conn, [NetErr(IOErr)])
		accept! = |Listener.(listener)|
			match Host.accept!(listener) {
				Ok(socket) => Ok(Conn.(socket))
				Err(err) => Err(NetErr(err))
			}
	}

	Conn :: Host.Socket.{
		write! : Conn, List(U8) => Try({}, [NetErr(IOErr)])
		write! = |Conn.(socket), bytes| net_err(Host.socket_write!(socket, bytes))
	}

	listen! : {} => Try(Listener, [NetErr(IOErr)])
	listen! = |{}|
		match Host.listen!({}) {
			Ok(socket) => Ok(Listener.(socket))
			Err(err) => Err(NetErr(err))
		}

	net_err : Try(ok, IOErr) -> Try(ok, [NetErr(IOErr)])
	net_err = |result|
		match result {
			Ok(value) => Ok(value)
			Err(err) => Err(NetErr(err))
		}
}
