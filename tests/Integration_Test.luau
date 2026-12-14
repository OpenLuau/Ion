--!strict
-- Portable integration tests compile fresh bindings and loop back real frames.
return function(register: (string, () -> ()) -> (), serializer: any, network: any, generate: any, env: any)
	local Vec3 = env.Vector3
	local Vec2 = env.Vector2
	local Col3 = env.Color3
	local CF = env.CFrame

	local function pair(schema: any, opts: any?)
		type Receive = (string?, buffer, boolean) -> ()
		local sRecv: Receive, cRecv: Receive
		local players = { "p1", "p2", "p3" }
		local sent: { [any]: { buffer } } = {
			p1 = {},
			p2 = {},
			p3 = {},
		}
		local server = network.create("Integration", schema, opts, function(_n, _sig, _t, recv, _fl)
			sRecv = recv
			return {
				server = true,
				players = function()
					return players
				end,
				isPlayer = function(player: any)
					return player == "p1" or player == "p2" or player == "p3"
				end,
				send = function(player: any, data: buffer, lossy: boolean)
					if player == nil then
						for _, pl in players do
							table.insert(sent[pl], data)
						end
						cRecv(nil, data, lossy)
					else
						table.insert(sent[player], data)
						if player == "p1" then
							cRecv(nil, data, lossy)
						end
					end
				end,
				dispatch = function<Args...>(callback: (Args...) -> (), ...: Args...)
					callback(...)
				end,
				close = function() end,
			}
		end)
		local client = network.create("Integration", schema, opts, function(_n, _sig, _t, recv, _fl)
			cRecv = recv
			return {
				server = false,
				players = function()
					return {}
				end,
				isPlayer = function()
					return false
				end,
				send = function(_p: unknown, data: buffer, lossy: boolean)
					sRecv("p1", data, lossy)
				end,
				dispatch = function<Args...>(callback: (Args...) -> (), ...: Args...)
					callback(...)
				end,
				close = function() end,
			}
		end)
		return server, client, sent, sRecv, cRecv
	end

	register("Generated readers reject missing elements in dense arrays", function()
		local function schema(codec: any)
			return {
				List = codec.struct({
					values = codec.array(codec.optional(codec.u8), 2),
				}),
			}
		end
		local compiled = env.load(generate(serializer, schema), "OptionalItems")()
		local codec = serializer.bind(schema(serializer).List, compiled)
		assert(codec._compiled)
		assert(not pcall(serializer.decode, codec, buffer.fromstring("\1\0\0")))
		assert(serializer.decode(codec, buffer.fromstring("\1\0\1\7")).values[1] == 7)
	end)

	register("Scheduled views keep their data when the next frame arrives", function()
		local function schema(codec: any)
			return {
				Snap = codec.struct({
					["end"] = codec.u8,
					items = codec.array(codec.struct({
						id = codec.u16,
					}), 4),
				}),
			}
		end
		local server, client = pair({
			Snap = network.event(1, schema(serializer).Snap, {
				direction = "serverToClient",
			}),
		}, {
			compiled = env.load(generate(serializer, schema), "ScheduledView")(),
		})
		local views = {}
		client.Snap:OnClientView(function(view: any)
			table.insert(views, view)
		end)
		for id = 1, 2 do
			server.Snap:FireClient("p1", {
				["end"] = id,
				items = { {
					id = id,
				} },
			})
		end
		assert(views[1]["end"]() == 1 and views[1].items_get(1) == 1)
		assert(views[2]["end"]() == 2 and views[2].items_get(1) == 2)
		assert(not pcall(views[1].items_get, 0) and not pcall(views[1].items_get, 2))
		server:Destroy()
		client:Destroy()
	end)

	register("Invalid replies fail the request and release the pending slot", function()
		local server, client = pair({
			Lookup = network.query(1, serializer.u8, serializer.u8),
		}, {
			sync = true,
		})
		server.Lookup:OnInvoke(function()
			return 256
		end)
		local complete, problem
		local thread = coroutine.create(function()
			complete, problem = pcall(client.Lookup.Invoke, client.Lookup, 1)
		end)
		assert(coroutine.resume(thread))
		assert(complete == false and string.find(tostring(problem), "invalid query response", 1, true))
		assert(next(client._state.pendingQ) == nil)
		assert(server:Stats().Lookup.sent == 1 and client:Stats().Lookup.received == 1)
		server:Destroy()
		client:Destroy()
	end)

	register("Query timeouts and frame limits are checked before sending", function()
		local payload = serializer.bytes(65535)
		local server, client = pair({
			Save = network.query(255, payload, serializer.bool),
		}, {
			sync = true,
		})
		server.Save:OnInvoke(function()
			return true
		end)
		local data = buffer.create(65529)
		for _, timeout in { 0, -1, 0 / 0, math.huge } do
			assert(not pcall(client.Save.Invoke, client.Save, data, timeout))
		end
		assert(not pcall(client.Save.Invoke, client.Save, buffer.create(65530)))
		assert(client:Stats().Save.sent == 0 and next(client._state.pendingQ) == nil)
		assert(client.Save:Invoke(data))
		server:Destroy()
		client:Destroy()
	end)

	register("View listeners retain their interface across batches and ordinary listeners", function()
		local function schema(codec: any)
			return {
				Rows = codec.struct({
					items = codec.array(codec.struct({
						enabled = codec.bool,
						id = codec.u16,
					}), 4),
				}),
			}
		end
		local server, client, _, _, receive = pair({
			Rows = network.event(1, schema(serializer).Rows, {
				direction = "serverToClient",
			}),
		}, {
			batch = true,
			compiled = env.load(generate(serializer, schema), "ViewRows")(),
		})
		local received = {}
		client.Rows:OnClientView(function(view: any)
			assert(view.items_len() == 1)
			local active, id = view.items_get(1)
			assert(active)
			table.insert(received, id)
		end)
		receive(nil, buffer.fromstring("\1\1\0\2\1\0"), false)
		assert(#received == 0, "invalid boolean reached the view")
		local normal = 0
		client.Rows:OnClient(function()
			normal += 1
		end)
		for id = 1, 2 do
			server.Rows:FireClient("p1", {
				items = { {
					enabled = true,
					id = id,
				} },
			})
		end
		server:Flush()
		assert(normal == 2 and received[1] == 1 and received[2] == 2)
		server:Destroy()
		client:Destroy()
	end)

	register("i8, f16, varint, zigzag round-trip and bounds", function()
		for _, value in { -128, -1, 0, 1, 127 } do
			local packet = serializer.encode(serializer.i8, value)
			assert(buffer.len(packet) == 1 and serializer.decode(serializer.i8, packet) == value)
		end
		assert(not pcall(serializer.encode, serializer.i8, 128) and not pcall(serializer.encode, serializer.i8, -129) and not pcall(serializer.encode, serializer.i8, 1.5))

		for _, value in { 0, 0.5, -1.25, 42.5, 1024, -65504, 0.0001 } do
			local packet = serializer.encode(serializer.f16, value)
			assert(buffer.len(packet) == 2)
			local dec = serializer.decode(serializer.f16, packet)
			assert(math.abs(dec - value) <= math.max(1e-3, math.abs(value) * 0.002), `f16 mismatch {value} vs {dec}`)
		end
		assert(not pcall(serializer.encode, serializer.f16, 70000) and not pcall(serializer.encode, serializer.f16, 0 / 0))

		local vcases = { { 0, 1 }, { 127, 1 }, { 128, 2 }, { 16383, 2 }, { 16384, 3 }, { 2097151, 3 }, { 268435455, 4 }, { 4294967295, 5 } }
		for _, case in vcases do
			local packet = serializer.encode(serializer.varint, case[1])
			assert(buffer.len(packet) == case[2] and serializer.decode(serializer.varint, packet) == case[1])
		end
		assert(not pcall(serializer.encode, serializer.varint, -1))

		for _, value in { 0, -1, 1, -64, 63, -10000, 10000, -2147483648, 2147483647 } do
			local packet = serializer.encode(serializer.zigzag, value)
			assert(serializer.decode(serializer.zigzag, packet) == value)
		end
		assert(buffer.len(serializer.encode(serializer.zigzag, -1)) == 1 and buffer.len(serializer.encode(serializer.zigzag, 63)) == 1)
	end)

	register("vector2, color3, and 18B smallest-3 quaternion cframe", function()
		if Vec2 then
			local v2 = Vec2.new(12.5, -99.25)
			local packet = serializer.encode(serializer.vector2, v2)
			assert(buffer.len(packet) == 8)
			local decoded = serializer.decode(serializer.vector2, packet)
			assert(math.abs(decoded.X - v2.X) < 1e-4 and math.abs(decoded.Y - v2.Y) < 1e-4)
		end
		if Col3 then
			local c3 = Col3.fromRGB(12, 128, 250)
			local packet = serializer.encode(serializer.color3, c3)
			assert(buffer.len(packet) == 3)
			local decoded = serializer.decode(serializer.color3, packet)
			assert(math.abs(decoded.R - c3.R) < 0.01 and math.abs(decoded.G - c3.G) < 0.01 and math.abs(decoded.B - c3.B) < 0.01)
		end
		if CF then
			local angles = { CF.new(1, 2, 3), CF.new(-50, 12.5, 99) * CF.Angles(1.2, 0.3, -0.7), CF.new(0, 0, 0) * CF.Angles(math.pi, 0, 0), CF.new(5, -5, 5) * CF.Angles(0, math.pi, 0), CF.new(10, 20, 30) * CF.Angles(0, 0, math.pi), CF.new(7, 8, 9) * CF.Angles(0.8, 1.9, 2.4) }
			for _, cf in angles do
				local packet = serializer.encode(serializer.cframe, cf)
				assert(buffer.len(packet) == 18)
				local decoded = serializer.decode(serializer.cframe, packet)
				assert((decoded.Position - cf.Position).Magnitude < 1e-3, "cframe pos mismatch")
				local _, angErr = (cf:Inverse() * decoded):ToAxisAngle()
				assert(math.abs(angErr) < 0.002, `cframe angle error {angErr}`)
			end
			assert(not pcall(serializer.encode, serializer.cframe, Vec3.new(0, 0, 0)))
		end
	end)

	register("bytes, bitarray, bitflags, enum, optional, union, map", function()
		local raw = buffer.fromstring("ion-binary\0\255")
		local bb = serializer.encode(serializer.bytes(64), raw)
		assert(buffer.tostring(serializer.decode(serializer.bytes(64), bb)) == buffer.tostring(raw))
		assert(not pcall(serializer.encode, serializer.bytes(4), raw))

		local ba = serializer.bitarray(1000)
		for _, count in { 0, 1, 7, 8, 9, 31, 32, 33, 1000 } do
			local arr = table.create(count)
			for i = 1, count do
				arr[i] = (i % 3 == 0)
			end
			local enc = serializer.encode(ba, arr)
			assert(buffer.len(enc) == 2 + math.ceil(count / 8))
			local dec = serializer.decode(ba, enc)
			assert(#dec == count)
			for i = 1, count do
				assert(dec[i] == arr[i])
			end
		end
		assert(not pcall(serializer.encode, serializer.bitarray(4), { true, false, true, false, true }))

		local bf = serializer.bitflags({ "jump", "sprint", "crouch", "fire" })
		assert(bf.size == 1)
		local bfe = serializer.encode(bf, {
			jump = true,
			fire = true,
		})
		local bfd = serializer.decode(bf, bfe)
		assert(bfd.jump == true and bfd.fire == true and bfd.sprint == false and bfd.crouch == false)
		assert(not pcall(serializer.encode, bf, {
			unknown = true,
		}))

		local en = serializer.enum({ "idle", "walk", "run" })
		assert(en.size == 1 and serializer.decode(en, serializer.encode(en, "run")) == "run")
		assert(not pcall(serializer.encode, en, "fly"))

		local opt = serializer.optional(serializer.u32)
		assert(buffer.len(serializer.encode(opt, nil)) == 1 and serializer.decode(opt, serializer.encode(opt, nil)) == nil)
		assert(buffer.len(serializer.encode(opt, 999)) == 5 and serializer.decode(opt, serializer.encode(opt, 999)) == 999)

		local un = serializer.union("kind", {
			hit = serializer.struct({
				kind = serializer.enum({ "hit" }),
				dmg = serializer.u16,
			}),
			heal = serializer.struct({
				kind = serializer.enum({ "heal" }),
				amt = serializer.u8,
			}),
		})
		local u1 = serializer.decode(un, serializer.encode(un, {
			kind = "hit",
			dmg = 420,
		}))
		local u2 = serializer.decode(un, serializer.encode(un, {
			kind = "heal",
			amt = 50,
		}))
		assert(u1.kind == "hit" and u1.dmg == 420 and u2.kind == "heal" and u2.amt == 50)
		assert(not pcall(serializer.encode, un, {
			kind = "nope",
		}))

		local mp = serializer.map(serializer.string(16), serializer.u16, 10)
		local md = serializer.decode(mp, serializer.encode(mp, {
			gold = 500,
			gems = 12,
		}))
		assert(md.gold == 500 and md.gems == 12)
	end)

	register("S.columns end-to-end SoA and compiled parity", function()
		local factory = function(factorySerializer: any)
			return {
				Cols = factorySerializer.columns({
					id = factorySerializer.u16,
					pos = factorySerializer.vector3,
					hp = factorySerializer.u8,
				}, 64),
				Wrapped = factorySerializer.struct({
					tick = factorySerializer.u32,
					units = factorySerializer.columns({
						id = factorySerializer.u16,
						pos = factorySerializer.packedVector3(0.0625),
					}, 64),
				}),
				Rich = factorySerializer.struct({
					name = factorySerializer.string(32),
					tag = factorySerializer.optional(factorySerializer.u16),
					bits = factorySerializer.bitarray(64),
					blob = factorySerializer.bytes(32),
					meta = factorySerializer.struct({
						x = factorySerializer.i8,
						y = factorySerializer.f32,
					}),
					ids = factorySerializer.array(factorySerializer.u16, 16),
					flags = factorySerializer.array(factorySerializer.bool, 16),
				}),
			}
		end
		local schemas = factory(serializer)
		local src = generate(serializer, factory)
		local compiled = env.load(src, "GeneratedRecords")()
		assert(compiled[schemas.Cols.signature] and compiled[schemas.Wrapped.signature] and compiled[schemas.Rich.signature])

		local compiledColumns = serializer.bind(schemas.Cols, compiled)
		for _, codec in { schemas.Cols, compiledColumns } do
			local invalid: any = {
				id = {},
				pos = {},
				hp = {},
				extra = {},
			}
			assert(not pcall(serializer.encode, codec, invalid))
			invalid.extra = nil
			invalid.id.note = true
			assert(not pcall(serializer.encode, codec, invalid))
		end
		local colSample = {
			id = { 1, 2, 3 },
			pos = { Vec3.new(1, 2, 3), Vec3.new(4, 5, 6), Vec3.new(-1, 0, 9) },
			hp = { 100, 80, 55 },
		}
		local cCols = serializer.bind(schemas.Cols, compiled)
		local bPlain, bComp = serializer.encode(schemas.Cols, colSample), serializer.encode(cCols, colSample)
		assert(buffer.tostring(bPlain) == buffer.tostring(bComp), "S.columns wire mismatch")
		local dComp = serializer.decode(cCols, bComp)
		assert(#dComp.id == 3 and dComp.id[2] == 2 and dComp.hp[3] == 55 and dComp.pos[1].X == 1)

		local richSample: { [string]: unknown } = {
			name = "hero",
			tag = 77,
			bits = { true, false, true, true, false, false, true, false, true },
			blob = buffer.fromstring("abc"),
			meta = {
				x = -42,
				y = 3.5,
			},
			ids = { 10, 20, 30 },
			flags = { true, false, true },
		}
		local cRich = serializer.bind(schemas.Rich, compiled)
		local rbPlain, rbComp = serializer.encode(schemas.Rich, richSample), serializer.encode(cRich, richSample)
		assert(buffer.tostring(rbPlain) == buffer.tostring(rbComp), "Rich struct wire mismatch")
		local rd = serializer.decode(cRich, rbComp)
		assert(rd.name == "hero" and rd.tag == 77 and #rd.bits == 9 and rd.bits[9] == true and rd.meta.x == -42 and rd.ids[3] == 30)
		richSample.tag = nil
		assert(serializer.decode(cRich, serializer.encode(cRich, richSample)).tag == nil)
	end)

	register("Synchronous views reuse storage after the listener returns", function()
		local factory = function(factorySerializer: any)
			return {
				Snap = factorySerializer.struct({
					seq = factorySerializer.u32,
					mobs = factorySerializer.array(factorySerializer.struct({
						id = factorySerializer.u16,
						pos = factorySerializer.vector3,
					}), 16),
				}),
			}
		end
		local schemas = factory(serializer)
		local compiled = env.load(generate(serializer, factory), "View")()
		local server, client, _sent, _sR, cRecv = pair({
			Snap = network.event(1, schemas.Snap, {
				direction = "serverToClient",
			}),
		}, {
			compiled = compiled,
			sync = true,
			trustedSend = true,
		})
		local seen: {
			{
				seq: number,
				n: number,
				sum: number,
			}
		} = {}
		local firstView: any = nil
		client.Snap:OnClientView(function(view: any)
			if not firstView then
				firstView = view
			else
				assert(view == firstView, "flyweight view must reuse object")
			end
			local sum = 0
			for i = 1, view.mobs_len() do
				local id, pos = view.mobs_get(i)
				sum += id + pos.X
			end
			table.insert(seen, {
				seq = view.seq(),
				n = view.mobs_len(),
				sum = sum,
			})
		end)
		server.Snap:FireClient("p1", {
			seq = 10,
			mobs = { {
				id = 1,
				pos = Vec3.new(2, 0, 0),
			}, {
				id = 3,
				pos = Vec3.new(4, 0, 0),
			} },
		})
		server.Snap:FireClient("p1", {
			seq = 11,
			mobs = { {
				id = 5,
				pos = Vec3.new(6, 0, 0),
			} },
		})
		-- Corrupt truncated buffer (claims 5 mobs in 7 bytes) must be ignored safely
		cRecv(nil, buffer.fromstring("\1\5\0\0\0\0\0"), false)
		assert(#seen == 2 and seen[1].seq == 10 and seen[1].sum == 10 and seen[2].seq == 11 and seen[2].sum == 11)
		server:Destroy()
		client:Destroy()
	end)

	register("Query replies, handler errors and cancellation on destroy", function()
		local reqC = serializer.struct({
			a = serializer.u16,
			b = serializer.u16,
		})
		local resC = serializer.struct({
			sum = serializer.u32,
		})
		local server, client = pair({
			Add = network.query(1, reqC, resC),
		}, {
			sync = true,
		})
		local conn = server.Add:OnInvoke(function(_p: unknown, req: any)
			if req.a == 999 then
				error("boom-server")
			end
			return {
				sum = req.a + req.b,
			}
		end)
		local ok1: boolean, res1: {
			sum: number,
		}
		local t1 = coroutine.create(function()
			ok1, res1 = pcall(function()
				return client.Add:Invoke({
					a = 17,
					b = 25,
				})
			end)
		end)
		assert(coroutine.resume(t1))
		assert(ok1 and res1.sum == 42, "RPC success failed")

		local ok2, err2
		local t2 = coroutine.create(function()
			ok2, err2 = pcall(function()
				return client.Add:Invoke({
					a = 999,
					b = 1,
				})
			end)
		end)
		assert(coroutine.resume(t2))
		assert(not ok2 and tostring(err2):find("boom-server", 1, true), "RPC error propagation failed")

		-- Pending query cancelled on Destroy (no handler sends reply, so Invoke yields)
		conn:Disconnect()
		local ok3, err3
		local t3 = coroutine.create(function()
			ok3, err3 = pcall(function()
				return client.Add:Invoke({
					a = 1,
					b = 2,
				})
			end)
		end)
		assert(coroutine.resume(t3))
		client:Destroy()
		assert(not ok3 and tostring(err3):find("destroyed", 1, true), "RPC destroy cancellation failed")
		server:Destroy()
	end)

	register("checked sender rollback, grouped runs and uneven tails", function()
		local factory = function(factorySerializer: any)
			return {
				Tiny = factorySerializer.struct({
					seq = factorySerializer.u32,
					flag = factorySerializer.bool,
				}),
			}
		end
		local tiny = factory(serializer).Tiny
		local compiled = env.load(generate(serializer, factory), "Grouped")()
		local out = {
			direction = "serverToClient",
		}
		local server, client, sent, _, recv = pair({
			A = network.event(1, tiny, out),
			B = network.event(2, tiny, out),
			C = network.event(3, serializer.u8, out),
		}, {
			batch = true,
			compiled = compiled,
			sync = true,
		})
		local seen, groups = {}, {}
		client.A:OnClient(function(value: any)
			table.insert(seen, value.seq)
		end)
		client.B:OnClient(function(value: any)
			table.insert(seen, -value.seq)
		end)
		client.C:OnClient(function(value: number)
			table.insert(seen, value)
		end)
		client.A:OnClientBatch(function(rows: any)
			table.insert(groups, #rows)
		end)
		for i = 1, 1000 do
			local ch = if (i - 1) % 4 < 2 then server.A else server.B
			ch:FireClient("p1", {
				seq = i,
				flag = true,
			})
			if i == 2 then
				assert(not pcall(ch.FireClient, ch, "p1", {
					seq = i,
					flag = true,
					extra = 1,
				}))
				assert(not pcall(ch.FireClient, ch, "p1", {
					seq = -1,
					flag = true,
				}))
			end
		end
		server:Flush()
		assert(#seen == 1000 and #groups == 250 and server:Stats().A.sent == 500)
		for i, value in seen do
			assert(value == (if (i - 1) % 4 < 2 then i else -i))
		end
		local frame = sent.p1[1]
		buffer.writeu8(frame, 5995, 2)
		recv(nil, frame, false)
		assert(#seen == 1000 and #groups == 250)
		server.C:FireClient("p1", 77)
		for i = 1, 37 do
			server.A:FireClient("p1", {
				seq = i,
				flag = false,
			})
		end
		server:Flush()
		assert(seen[1001] == 77 and seen[1038] == 37 and groups[251] == 37)
		server:Destroy()
		client:Destroy()
	end)

	register("integer batches validate before dispatch and preserve client identity", function()
		local function schema(codec: any)
			return {
				Byte = codec.u8,
				Delta = codec.i16,
			}
		end
		local bindings = env.load(generate(serializer, schema), "Integers")()
		local upload = {
			direction = "clientToServer",
		}
		local server, client, _, receive = pair({
			Byte = network.event(1, serializer.u8, upload),
			Delta = network.event(2, serializer.i16, upload),
		}, {
			compiled = bindings,
			batch = true,
			sync = true,
			shareRepeats = true,
		})
		local send = client.Byte:Sender()
		local values = {}
		local function record(player: string, value: number)
			table.insert(values, if player == "p1" then value else -99999)
		end
		server.Byte:OnServer(record)
		server.Delta:OnServer(record)
		assert(not pcall(server.Byte.Sender, server.Byte))
		send(0)
		for _, invalid in { -1, 256, 1.5, 0 / 0, "1", false } do
			assert(not pcall(send, invalid))
		end
		client.Byte:Fire(255)
		client:Flush()
		client.Delta:Fire(-32768)
		client.Delta:Fire(32767)
		client:Flush()
		send(5)
		client.Delta:Fire(-2)
		send(6)
		client:Flush()
		receive("p1", buffer.fromstring("\1\7\1\8\2\1"), false)
		receive("p1", buffer.fromstring("\1\7\1"), false)
		assert(table.concat(values, ",") == "0,255,-32768,32767,5,-2,6")
		assert(server:Stats().Byte.received == 4 and client:Stats().Byte.sentBytes == 4)
		client:Destroy()
		assert(not pcall(send, 1))
		server:Destroy()
	end)

	register("bulk integers preserve pending bytes on failure", function()
		local function factory(codec: any)
			return {
				Byte = codec.u8,
				Delta = codec.i16,
			}
		end
		local up = {
			direction = "clientToServer",
		}
		local server, client = pair({
			Byte = network.event(1, serializer.u8, up),
			Delta = network.event(2, serializer.i16, up),
		}, {
			batch = true,
			sync = true,
			compiled = env.load(generate(serializer, factory), "BatchIntegers")(),
		})
		local seen = {}
		local function record(_: string, value: number)
			table.insert(seen, value)
		end
		server.Byte:OnServer(record)
		server.Delta:OnServer(record)
		client.Byte:FireMany({ 0, 255 })
		assert(not pcall(client.Byte.FireMany, client.Byte, { 1, 256 }))
		assert(not pcall(client.Byte.FireMany, client.Byte, {
			[1] = 1,
			extra = 2,
		}))
		assert(not pcall(client.Delta.FireMany, client.Delta, { 2, 32768 }))
		client.Delta:FireMany({ -32768, 32767 })
		client:Flush()
		assert(table.concat(seen, ",") == "0,255,-32768,32767")
		assert(client:Stats().Byte.sent == 2 and client:Stats().Delta.sent == 2)
		client:Destroy()
		server:Destroy()
	end)

	register("long headers keep queries, events and counters distinct", function()
		local server, client, _, receive = pair({
			Lookup = network.query(65535, serializer.u8, serializer.u16),
			Wide = network.event(255, serializer.u16, {
				direction = "clientToServer",
			}),
			Short = network.event(1, serializer.u8, {
				direction = "clientToServer",
			}),
		}, {
			batch = true,
			sync = true,
		})
		server.Lookup:OnInvoke(function(_: string, value: number)
			return value + 1
		end)
		assert(client.Lookup:Invoke(255) == 256)
		local values = {}
		local function record(_: string, value: number)
			table.insert(values, value)
		end
		server.Wide:OnServer(record)
		server.Short:OnServer(record)
		client.Wide:Fire(42)
		client:Flush()
		client.Short:Fire(2)
		client.Wide:Fire(3)
		client:Flush()
		receive("p1", buffer.fromstring("\255\1\0\8"), false)
		receive("p1", buffer.fromstring("\1\8\255"), false)
		receive("p1", buffer.fromstring("\255\255\255\1\0\2"), true)
		assert(table.concat(values, ",") == "42,2,3")
		local stats = server:Stats()
		assert(stats.Lookup.received == 1 and stats.Wide.receivedBytes == 4)
		client:Destroy()
		server:Destroy()
	end)

	register("top-level array bindings preserve limits, tails and bytes", function()
		local function schema(codec: any)
			return {
				Flags = codec.array(codec.bool, 65),
				Rows = codec.shortArray(codec.struct({
					id = codec.u8,
				}), 3),
				Positions = codec.fixedArray(codec.vector3, 2),
				Buffers = codec.array(codec.bytes(16), 2),
			}
		end
		local codecs = schema(serializer)
		local bindings = env.load(generate(serializer, schema), "Arrays")()
		assert(not bindings[codecs.Buffers.signature])
		local function roundTrip(codec: any, values: any)
			local bound = serializer.bind(codec, bindings)
			assert(bound ~= codec)
			local bytes = serializer.encode(bound, values)
			assert(buffer.tostring(bytes) == buffer.tostring(serializer.encode(codec, values)))
			local decoded = serializer.decode(bound, bytes)
			assert(buffer.tostring(bytes) == buffer.tostring(serializer.encode(codec, decoded)))
		end
		for length = 0, 65 do
			local flags = table.create(length, false)
			for index = 1, length, 3 do
				flags[index] = true
			end
			roundTrip(codecs.Flags, flags)
		end
		roundTrip(codecs.Rows, { {
			id = 42,
		}, {
			id = 0,
		} })
		roundTrip(codecs.Positions, { Vec3.new(1, 2, 3), Vec3.new(-1, 2, 0) })
		local flags = serializer.bind(codecs.Flags, bindings)
		assert(not pcall(serializer.encode, flags, table.create(66, false)))
		assert(not pcall(serializer.encode, serializer.bind(codecs.Rows, bindings), { {
			id = 256,
		} }))
		for index = 2, 8 do
			local invalid = buffer.create(9)
			buffer.writeu16(invalid, 0, 7)
			buffer.writeu8(invalid, index, 2)
			assert(not pcall(serializer.decode, flags, invalid))
		end
	end)

	register("repeated string arrays take snapshots and recheck mutations", function()
		local function schema(codec: any)
			return {
				Names = codec.array(codec.string(4), 3),
			}
		end
		local server, client = pair({
			Names = network.event(1, schema(serializer).Names, {
				direction = "clientToServer",
			}),
		}, {
			compiled = env.load(generate(serializer, schema), "Names")(),
			batch = true,
			sync = true,
			shareRepeats = true,
		})
		local send = client.Names:Sender()
		local received = {}
		server.Names:OnServer(function(_: string, names: { string })
			table.insert(received, names[1])
		end)
		local names = { "red" }
		for _ = 1, 5 do
			send(names)
		end
		names[1] = "green"
		assert(not pcall(send, names))
		names[1] = "blue"
		send(names)
		client:Flush()
		assert(table.concat(received, ",") == "red,red,red,red,red,blue")
		assert(client:Stats().Names.predictionHits > 0)
		client:Destroy()
		server:Destroy()
	end)

	register("sync server repeats survive errors and listener changes", function()
		local factory = function(factorySerializer: any)
			return {
				Tiny = factorySerializer.struct({
					seq = factorySerializer.u32,
					flag = factorySerializer.bool,
				}),
			}
		end
		local compiled = env.load(generate(serializer, factory), "Repeated")()
		local server, client = pair({
			A = network.event(1, factory(serializer).Tiny, {
				direction = "clientToServer",
			}),
		}, {
			batch = true,
			shareRepeats = true,
			compiled = compiled,
			sync = true,
		})
		local function send()
			for _ = 1, 10 do
				client.A:Fire({
					seq = 42,
					flag = false,
				})
			end
			client:Flush()
		end
		send()
		local seen, batch = 0, 0
		local subscription: any
		subscription = server.A:OnServer(function()
			subscription:Disconnect()
			server.A:OnServer(function(player: any, row: any)
				if player == "p1" and row.seq == 42 then
					seen += 1
				end
			end)
			error("expected server listener failure")
		end)
		server.A:OnServerBatch(function(player: any, rows: any)
			if player == "p1" then
				batch = #rows
			end
		end)
		send()
		assert(seen == 9 and batch == 10 and server:Stats().A.received == 20)
		server:Destroy()
		client:Destroy()
	end)

	register("Broadcast queues isolate private sends from specialized writers", function()
		local factory = function(factorySerializer: any)
			return {
				Ping = factorySerializer.struct({
					seq = factorySerializer.u32,
					flag = factorySerializer.bool,
				}),
			}
		end
		local schemas = factory(serializer)
		local compiled = env.load(generate(serializer, factory), "Specialized")()
		local server, client, sent = pair({
			Ping = network.event(1, schemas.Ping, {
				direction = "serverToClient",
			}),
		}, {
			batch = true,
			compiled = compiled,
			trustedSend = true,
			sync = true,
		})
		local got = {}
		client.Ping:OnClient(function(value: any)
			table.insert(got, value.seq)
		end)
		server.Ping:FireAll({
			seq = 1,
			flag = true,
		})
		server.Ping:FireAll({
			seq = 2,
			flag = false,
		})
		server:Flush()
		assert(sent.p1[1] == sent.p2[1] and sent.p2[1] == sent.p3[1], "FireAll should share single buffer")
		assert(#got == 2 and got[1] == 1 and got[2] == 2)

		-- Mix FireAll -> FireClient(p1) -> Flush: p1 gets extra event, p2 & p3 still share broadcast buffer!
		server.Ping:FireAll({
			seq = 3,
			flag = true,
		})
		server.Ping:FireClient("p1", {
			seq = 4,
			flag = false,
		})
		server:Flush()
		assert(sent.p2[2] == sent.p3[2] and sent.p1[2] ~= sent.p2[2], "CoW must split only p1")
		assert(#got == 4 and got[3] == 3 and got[4] == 4)
		server:Destroy()
		client:Destroy()
	end)

	register("Invalid frames deliver no values", function()
		local factory = function(factorySerializer: any)
			return {
				Tiny = factorySerializer.struct({
					seq = factorySerializer.u32,
					flag = factorySerializer.bool,
				}),
				Vec = factorySerializer.struct({
					pos = factorySerializer.vector3,
				}),
				Bools = factorySerializer.struct({
					list = factorySerializer.array(factorySerializer.bool, 64),
				}),
			}
		end
		local schemas = factory(serializer)
		local compiled = env.load(generate(serializer, factory), "InvalidFrames")()
		local server, client, _s, _sr, cRecv = pair({
			Tiny = network.event(1, schemas.Tiny, {
				direction = "serverToClient",
			}),
			Vec = network.event(2, schemas.Vec, {
				direction = "serverToClient",
			}),
			Bools = network.event(3, schemas.Bools, {
				direction = "serverToClient",
			}),
		}, {
			compiled = compiled,
			sync = true,
		})
		local received = 0
		client.Tiny:OnClient(function()
			received += 1
		end)
		client.Vec:OnClient(function()
			received += 1
		end)
		client.Bools:OnClient(function()
			received += 1
		end)

		local badFrames = {
			buffer.create(0),
			buffer.fromstring("\0"),
			buffer.fromstring("\255"),
			buffer.fromstring("\99\1\2\3"),
			buffer.fromstring("\1\2\0\0\0\0"), -- invalid bool = 2
			buffer.fromstring("\1\1\0\0"), -- truncated Tiny
			buffer.fromstring("\3\0\100"), -- array count > limit 64
			buffer.fromstring("\3\4\0\1\0\2\1"), -- invalid bool byte inside array
		}
		local nanBuf = buffer.create(13)
		buffer.writeu8(nanBuf, 0, 2)
		buffer.writef32(nanBuf, 1, 0 / 0)
		table.insert(badFrames, nanBuf)
		for _, bf in badFrames do
			cRecv(nil, bf, false)
			cRecv(nil, bf, true)
		end
		assert(received == 0, `fuzz frames leaked {received} callbacks`)
		server:Destroy()
		client:Destroy()
	end)
end
