class_name Game
extends RefCounted
## Партия: данные + состояние + применение действий (ГДД 25.1 п.1).
##
## Интерфейс и ИИ меняют мир только через apply_action(). Каждое действие
## возвращает список событий (словари с полем "type"), которые слушает
## отображение. Ядро не знает ничего о рендеринге и вводе.

signal events_emitted(events: Array)

var data: GameData
var state: GameState


func _init(game_data: GameData, game_state: GameState = null) -> void:
	data = game_data
	state = game_state


# --- Создание партии --------------------------------------------------------------

## settings: map_size, map_type, speed, seed (int), num_civs, humans (массив id игроков-людей).
static func new_game(game_data: GameData, settings: Dictionary) -> Game:
	var s := GameState.new()
	var seed_value: int = int(settings.get("seed", 1))
	s.rng = GameRng.new(seed_value)
	var size_def := game_data.map_size(settings.get("map_size", "STANDARD"))
	var num_civs: int = int(settings.get("num_civs", size_def.get("civs", 8)))
	s.settings = {
		"map_size": settings.get("map_size", "STANDARD"),
		"map_type": settings.get("map_type", "CONTINENTS"),
		"speed": settings.get("speed", "STANDARD"),
		"seed": str(seed_value),
		"num_civs": num_civs,
	}
	if settings.has("turn_limit"):
		s.settings["turn_limit"] = maxi(1, int(settings["turn_limit"]))
	var gen := MapGenerator.new(game_data, s.rng)
	s.map = gen.generate(s.settings)
	s.start_positions = gen.start_positions
	var humans: Array = settings.get("humans", [0])
	# Цивилизации по игрокам; по умолчанию у первого — базовая (Рим), у остальных — заглушки.
	var civ_ids: Array = settings.get("civs", ["ROME"])
	var colors: Array = game_data.setup.get("player_colors", [])
	var game := Game.new(game_data, s)
	for pid in mini(num_civs, s.start_positions.size()):
		var p := Player.new()
		p.id = pid
		p.civ_trait_id = civ_ids[pid] if pid < civ_ids.size() else ""
		var civ: Dictionary = game_data.civs.get(p.civ_trait_id, {})
		p.name = civ.get("name", "Держава %d" % (pid + 1))
		var col: String = civ.get("color", colors[pid % colors.size()] if not colors.is_empty() else "#ffffff")
		p.color = Color.html(col)
		p.is_ai = not humans.has(pid)
		p.treasury = float(game_data.const_value("starting_treasury", 0))
		p.init_fog(s.map.size())
		s.players.append(p)
		game._spawn_start_units(pid, s.start_positions[pid])
	for u in s.units.values():
		UnitRules.note_strength(game, u.owner, u.type)
	for p in s.players:
		Visibility.recompute(game, p.id)
	Barbarians.setup(game)
	DiplomacyRules.initialize(game)
	s.current_player = 0
	game._begin_player_turn(0, [])
	return game


func _spawn_start_units(pid: int, start: int) -> void:
	var grid := state.map.grid
	var spots: Array[int] = [start]
	# Остальные юниты — на ближайшие свободные проходимые клетки той же суши.
	for t in grid.tiles_in_radius(start, 2):
		if t != start and state.map.is_land(t) and not state.map.is_mountain(t) \
				and state.map.continent[t] == state.map.continent[start]:
			spots.append(t)
	# Каждый юнит — на ближайшую клетку, где его слой (боевой/гражданский) свободен.
	for type in data.const_value("start_units", []):
		var layer_name := Movement.layer(self, type)
		var tile := start
		for spot in spots:
			if not _layer_taken(spot, layer_name):
				tile = spot
				break
		var u := state.add_unit(pid, type, tile)
		u.moves_left = Movement.max_moves(self, u)
		u.charges = int(data.unit_def(type).get("charges", 0))


func _layer_taken(tile: int, layer_name: String) -> bool:
	for u in state.units_at(tile):
		if Movement.layer(self, u.type) == layer_name:
			return true
	return false


# --- Действия ---------------------------------------------------------------------

## Применяет действие текущего игрока. Возвращает события; при ошибке — одно
## событие {"type": "error", "message": ...}, состояние не меняется.
func apply_action(action: Dictionary) -> Array:
	var events: Array = []
	if not state.result.is_empty():
		return [_error("Партия завершена")]
	match action.get("type", ""):
		"move_unit":
			_act_move_unit(action, events)
		"skip_unit":
			_act_skip_unit(action, events)
		"cancel_orders":
			var u := _own_unit(action, events)
			if u != null:
				u.orders = {}
		"sleep_unit":
			var u := _own_unit(action, events)
			if u != null:
				u.orders = {"type": "sleep"}
				events.append({"type": "unit_updated", "unit": u.id})
		"found_city":
			_act_found_city(action, events)
		"choose_pantheon":
			var err := ReligionRules.choose_pantheon(self, state.current_player, str(action.get("id", "")), events)
			if err != "":
				events.append(_error(err))
		"recruit_prophet", "recruit_missionary", "recruit_apostle", "recruit_inquisitor":
			var city := _own_city(action, events)
			if city != null:
				var err := ""
				match action["type"]:
					"recruit_prophet": err = ReligionRules.recruit_prophet(self, state.current_player, city, events)
					"recruit_missionary": err = ReligionRules.recruit_missionary(self, state.current_player, city, events)
					"recruit_apostle": err = ReligionRules.recruit_apostle(self, state.current_player, city, events)
					"recruit_inquisitor": err = ReligionRules.recruit_inquisitor(self, state.current_player, city, events)
				if err != "":
					events.append(_error(err))
		"found_religion", "spread_religion", "proclaim_belief", "start_inquisition", "purge_religion", "theological_attack":
			var unit := _own_unit(action, events)
			if unit != null:
				var err := ""
				match action["type"]:
					"found_religion": err = ReligionRules.found(self, unit, str(action.get("religion", "")), str(action.get("follower", "")), str(action.get("founder", "")), events, str(action.get("custom_name", "")))
					"spread_religion": err = ReligionRules.spread(self, unit, events)
					"proclaim_belief": err = ReligionRules.proclaim(self, unit, str(action.get("kind", "")), str(action.get("id", "")), events)
					"start_inquisition": err = ReligionRules.start_inquisition(self, unit, events)
					"purge_religion": err = ReligionRules.purge(self, unit, events)
					"theological_attack": err = ReligionRules.theological_attack(self, unit, state.unit(int(action.get("target_unit", -1))), events)
				if err != "":
					events.append(_error(err))
		"religious_protest":
			var err := ReligiousConflictRules.protest(self, state.current_player, int(action.get("incident", -1)), events)
			if err != "":
				events.append(_error(err))
		"respond_religious_protest":
			var err := ReligiousConflictRules.respond(self, state.current_player, int(action.get("request", -1)), bool(action.get("accept", false)), events)
			if err != "":
				events.append(_error(err))
		"build_improvement":
			_act_build_improvement(action, events)
		"harvest":
			var u := _own_unit(action, events)
			if u != null:
				var err := ImprovementRules.harvest(self, u, events)
				if err != "":
					events.append(_error(err))
		"set_production":
			_act_set_production(action, events)
		"recruit_great_person":
			var recruit_city := _own_city(action, events)
			if recruit_city != null:
				var recruit_err := GreatPeopleRules.recruit(self, state.current_player, recruit_city,
					str(action.get("kind", "")), bool(action.get("patronage", false)), events)
				if recruit_err != "":
					events.append(_error(recruit_err))
		"move_great_work":
			var source_city := _own_city(action, events)
			if source_city != null:
				var work_err := CultureRules.move_work(self, state.current_player, source_city,
					state.city(int(action.get("target_city", -1))), int(action.get("index", -1)), events)
				if work_err != "":
					events.append(_error(work_err))
		"recruit_naturalist", "recruit_rock_band":
			var culture_city := _own_city(action, events)
			if culture_city != null:
				var culture_err := ParkRules.recruit(self, state.current_player, culture_city, events) \
					if action["type"] == "recruit_naturalist" else RockBandRules.recruit(self, state.current_player, culture_city, events)
				if culture_err != "":
					events.append(_error(culture_err))
		"found_park", "perform_concert":
			var culture_unit := _own_unit(action, events)
			if culture_unit != null:
				var culture_err := ParkRules.found(self, culture_unit, events) \
					if action["type"] == "found_park" else RockBandRules.perform(self, culture_unit, events)
				if culture_err != "":
					events.append(_error(culture_err))
		"purchase":
			_act_purchase(action, events)
		"set_doctrine":
			_act_set_doctrine(action, events)
		"buy_tile":
			_act_buy_tile(action, events)
		"set_research":
			_act_set_research(action, events)
		"send_delegation", "establish_embassy":
			var target := int(action.get("target", -1))
			var error := DiplomaticVisibility.send_delegation(self, state.current_player, target, events) \
				if action["type"] == "send_delegation" else DiplomaticVisibility.establish_embassy(self, state.current_player, target, events)
			if error != "":
				events.append(_error(error))
		"start_trade":
			_act_start_trade(action, events)
		"raid_trade":
			var u := _own_unit(action, events)
			if u != null:
				var trader := TradeRules.raid_target(self, u)
				if trader == null:
					events.append(_error("На клетке нет вражеского торговца для разграбления"))
				else:
					TradeRules.raid(self, u, trader, events)
		"set_government":
			var player := state.player(state.current_player)
			var id := str(action.get("id", ""))
			var err := GovernmentRules.government_error(self, player, id)
			if err != "":
				events.append(_error(err))
			else:
				GovernmentRules.change_government(self, player, id)
				events.append({"type": "government_changed", "player": player.id, "id": id})
		"set_policy":
			var player := state.player(state.current_player)
			var slot := int(action.get("slot", -1))
			var id := str(action.get("id", ""))
			var err := GovernmentRules.policy_error(self, player, slot, id)
			if err != "":
				events.append(_error(err))
			else:
				GovernmentRules.set_policy(player, slot, id)
				events.append({"type": "policy_changed", "player": player.id, "slot": slot, "id": id})
		"attack":
			var u := _own_unit(action, events)
			if u != null:
				var tile := int(action.get("target", -1))
				var err := Combat.attack_error(self, u, tile) if state.map.grid.is_valid_index(tile) else "Нет цели"
				if err != "":
					events.append(_error(err))
				else:
					Combat.attack(self, u, tile, events)
					_after_combat(events)
		"city_attack":
			var c := _own_city(action, events)
			if c != null:
				var tile := int(action.get("target", -1))
				var err := Combat.city_attack_error(self, c, tile) if state.map.grid.is_valid_index(tile) else "Нет цели"
				if err != "":
					events.append(_error(err))
				else:
					Combat.city_attack(self, c, tile, events)
		"district_attack":
			var c := _own_city(action, events)
			if c != null:
				var district_tile := int(action.get("district_tile", -1))
				var tile := int(action.get("target", -1))
				var err := Combat.district_attack_error(self, c, district_tile, tile) \
					if state.map.grid.is_valid_index(district_tile) and state.map.grid.is_valid_index(tile) else "Нет цели"
				if err != "":
					events.append(_error(err))
				else:
					Combat.district_attack(self, c, district_tile, tile, events)
		"fortify":
			var u := _own_unit(action, events)
			if u != null:
				var err := UnitRules.fortify_error(self, u)
				if err != "":
					events.append(_error(err))
				else:
					u.orders = {"type": "fortify"}
					events.append({"type": "unit_updated", "unit": u.id})
		"promote":
			var u := _own_unit(action, events)
			if u != null:
				var promo := str(action.get("promotion", ""))
				var err := UnitRules.promote_error(self, u, promo)
				if err != "":
					events.append(_error(err))
				else:
					UnitRules.promote(self, u, promo, events)
		"upgrade_unit":
			var u := _own_unit(action, events)
			if u != null:
				var err := UnitRules.upgrade_error(self, u)
				if err != "":
					events.append(_error(err))
				else:
					UnitRules.upgrade(self, u, events)
		"pillage":
			var u := _own_unit(action, events)
			if u != null:
				var err := UnitRules.pillage_error(self, u)
				if err != "":
					events.append(_error(err))
				else:
					UnitRules.pillage(self, u, events)
		"repair":
			var u := _own_unit(action, events)
			if u != null:
				var err := UnitRules.repair_error(self, u)
				if err != "":
					events.append(_error(err))
				else:
					state.map.pillaged[u.tile] = 0
					var district := DistrictRules.at(self, u.tile)
					if district.size() == 2 and district[1]["type"] != DistrictRules.CENTER:
						district[1]["hp"] = DistrictRules.max_hp(self, district[1])
					u.moves_left = 0.0
					u.acted = true
					var oc := state.city_owning(u.tile)
					CityRules.assign_citizens(self, oc)
					if district.size() == 2 and district[1]["type"] != DistrictRules.CENTER:
						events.append({"type": "district_repaired", "city": oc.id,
							"district": district[1]["type"], "tile": u.tile})
					else:
						events.append({"type": "improvement_built", "tile": u.tile, "improvement": state.map.improvement[u.tile]})
		"build_road":
			var u := _own_unit(action, events)
			if u != null:
				var err := UnitRules.build_road_error(self, u)
				if err != "":
					events.append(_error(err))
				else:
					UnitRules.build_road(self, u, events)
		"build_fort":
			var u := _own_unit(action, events)
			if u != null:
				var err := UnitRules.build_fort_error(self, u)
				if err != "":
					events.append(_error(err))
				else:
					UnitRules.build_fort(self, u, events)
		"equip":
			var u := _own_unit(action, events)
			if u != null:
				var slot := str(action.get("slot", ""))
				var opt := str(action.get("option", ""))
				var err := Army.equip_error(self, u, slot, opt)
				if err != "":
					events.append(_error(err))
				else:
					Army.equip(self, u, slot, opt, events)
		"attach_commander":
			var u := _own_unit(action, events)
			if u != null:
				var target := state.unit(int(action.get("target", -1)))
				var err := Army.attach_error(self, u, target)
				if err != "":
					events.append(_error(err))
				else:
					Army.attach(self, u, target, events)
		"detach_commander":
			var u := _own_unit(action, events)
			if u != null:
				if u.commander.is_empty():
					events.append(_error("У юнита нет командующего"))
				else:
					Army.detach(self, u, events)
		"declare_war":
			var target := int(action.get("target", -1))
			var error := UnitRules.declare_war_error(self, state.current_player, target)
			if error != "":
				events.append(_error(error))
			else:
				declare_war(state.current_player, target, events)
		"make_peace":
			var target := int(action.get("target", -1))
			var err := UnitRules.make_peace_error(self, state.current_player, target)
			if err != "":
				events.append(_error(err))
			else:
				state.set_war(state.current_player, target, false)
				events.append({"type": "peace_made", "player": state.current_player, "target": target})
		"propose_supply":
			DiplomacyRules.propose(self, action, events)
		"respond_supply":
			DiplomacyRules.respond(self, action, events)
		"cancel_supply":
			DiplomacyRules.cancel(self, action, events)
		"propose_treaty", "respond_treaty":
			var err := TreatyRules.propose(self, action, events) if action["type"] == "propose_treaty" \
				else TreatyRules.respond(self, action, events)
			if err != "":
				events.append(_error(err))
		"issue_demand", "respond_demand":
			var err := DemandRules.issue(self, action, events) if action["type"] == "issue_demand" \
				else DemandRules.respond(self, action, events)
			if err != "":
				events.append(_error(err))
		"congress_found", "congress_propose", "congress_vote":
			var error := ""
			match action["type"]:
				"congress_found": error = CongressRules.initiate(self, events)
				"congress_propose": error = CongressRules.propose(self, action, events)
				"congress_vote": error = CongressRules.cast_vote(self, action, events)
			if error != "":
				events.append(_error(error))
		"end_turn":
			var blocking := EmpireRules.blocking_decisions(self, state.current_player)
			if not blocking.is_empty() and not action.get("force", false):
				events.append(_error(blocking[0]["text"]))
			else:
				_act_end_turn(events)
		_:
			events.append(_error("Неизвестное действие: %s" % action.get("type", "")))
	CongressRules.apply_commerce_effects(self, events)
	for event in events:
		if event["type"] in ["war_declared", "pillaged", "city_captured", "city_destroyed", "city_conceded",
				"city_founded", "harvested", "improvement_built"]:
			DiplomacyRules.cancel_invalid_luxuries(self, events)
			break
	for event in events:
		if event["type"] in ["city_founded", "city_captured", "player_eliminated"]:
			VictoryRules.check_capitals(self, events)
			break
	for event in events:
		if event["type"] in ["religion_founded", "religion_spread", "religion_purged", "theological_combat",
				"city_founded", "city_captured", "city_conceded", "city_destroyed", "player_eliminated"]:
			VictoryRules.check_religion(self, events)
			break
	EmpireRules.record_research_events(self, events)
	if not events.is_empty():
		events_emitted.emit(events)
	return events


func _error(msg: String) -> Dictionary:
	return {"type": "error", "message": msg}


## Общие последствия объявления войны после проверки права на действие.
func declare_war(issuer: int, target: int, events: Array) -> void:
	state.set_war(issuer, target, true)
	DiplomaticVisibility.on_war(self, issuer, target)
	TreatyRules.on_war(self, issuer, target, events)
	ConcessionRules.update_loans(self, state.turn, events)
	TradeRules.cancel_invalid(self, events)
	for unit in state.units_of(target):
		if unit.orders.get("type", "") == "sleep":
			unit.orders = {}
	events.append({"type": "war_declared", "player": issuer, "target": target})


func _own_unit(action: Dictionary, events: Array) -> Unit:
	var u := state.unit(int(action.get("unit", -1)))
	if u == null:
		events.append(_error("Юнит не найден"))
		return null
	if u.owner != state.current_player:
		events.append(_error("Это не ваш юнит"))
		return null
	if not u.trade_route.is_empty():
		events.append(_error("Торговец в пути"))
		return null
	if ConcessionRules.legal_owner(self, u) != u.owner \
			and action.get("type", "") in ["upgrade_unit", "equip", "attach_commander", "detach_commander"]:
		events.append(_error("Подкрепление нельзя модернизировать, перевооружать или передавать командующему"))
		return null
	if action.get("type", "") not in ["move_unit", "skip_unit", "sleep_unit", "cancel_orders"] \
			and TreatyRules.withdrawing(self, u):
		events.append(_error("Юнит должен покинуть закрытую территорию"))
		return null
	return u


func _own_city(action: Dictionary, events: Array) -> City:
	var c := state.city(int(action.get("city", -1)))
	if c == null:
		events.append(_error("Город не найден"))
		return null
	if c.owner != state.current_player:
		events.append(_error("Это не ваш город"))
		return null
	return c


func _act_found_city(action: Dictionary, events: Array) -> void:
	var u := _own_unit(action, events)
	if u == null:
		return
	if not data.unit_def(u.type).get("abilities", []).has("FOUND_CITY"):
		events.append(_error("Этот юнит не может основать город"))
		return
	if u.moves_left <= 0.0:
		events.append(_error("Нет очков движения"))
		return
	var err := CityRules.found_city_error(self, u.owner, u.tile)
	if err != "":
		events.append(_error(err))
		return
	var tile := u.tile
	var pid := u.owner
	state.remove_unit(u.id)
	events.append({"type": "unit_consumed", "unit": u.id})
	var city := CityRules.found_city(self, pid, tile)
	events.append({"type": "city_founded", "city": city.id, "player": pid, "tile": tile})
	Visibility.recompute(self, pid)


func _act_build_improvement(action: Dictionary, events: Array) -> void:
	var u := _own_unit(action, events)
	if u == null:
		return
	var imp: String = action.get("improvement", "")
	var err := ImprovementRules.build_error(self, u, imp)
	if err == "" and u.moves_left <= 0.0:
		err = "Нет очков движения"
	if err != "":
		events.append(_error(err))
		return
	ImprovementRules.build(self, u, imp, events)


func _act_set_production(action: Dictionary, events: Array) -> void:
	var c := _own_city(action, events)
	if c == null:
		return
	var item := _item_from(action)
	var err := CityRules.build_error(self, c, item)
	if err == "" and item["kind"] == "district" and not item.has("tile"):
		err = "Выберите клетку для района"
	if err == "" and item["kind"] == "wonder" and not item.has("tile"):
		err = "Выберите клетку для чуда света"
	if err != "":
		events.append(_error(err))
		return
	if item["kind"] == "district" and DistrictRules.entry_at(c, int(item["tile"])).is_empty():
		DistrictRules.place(self, c, item["id"], int(item["tile"]))
		CityRules.assign_citizens(self, c)
		events.append({"type": "district_placed", "city": c.id, "district": item["id"], "tile": int(item["tile"])})
	if item["kind"] == "wonder" and WonderRules.entry_at(c, int(item["tile"])).is_empty():
		WonderRules.place(self, c, item["id"], int(item["tile"]))
		events.append({"type": "wonder_placed", "city": c.id, "wonder": item["id"], "tile": int(item["tile"])})
	# В очереди один объект: новый выбор заменяет текущий; прогресс прежнего сохраняется.
	c.queue = [item]
	events.append({"type": "city_updated", "city": c.id})


func _act_purchase(action: Dictionary, events: Array) -> void:
	var c := _own_city(action, events)
	if c == null:
		return
	var item := _item_from(action)
	var err := CityRules.build_error(self, c, item)
	if item["kind"] in ["project", "cultural_project", "wonder", "district_project"]:
		err = "Проекты нельзя купить за золото"
	if err == "" and item["kind"] in ["district", "district_upgrade", "district_repair"]:
		err = "Районы за золото не покупаются"
	var p := state.player(c.owner)
	var price := CityRules.purchase_cost(self, c, item)
	if err == "" and p.treasury < price:
		err = "Не хватает золота (нужно %d)" % price
	if err != "":
		events.append(_error(err))
		return
	if not CityRules.complete_item(self, c, item, events):
		events.append(_error("Юниту негде появиться"))
		return
	p.treasury -= price
	c.progress.erase(City.item_key(item))
	if not c.queue.is_empty() and City.item_key(c.queue[0]) == City.item_key(item):
		c.queue.pop_front()
	events.append({"type": "purchased", "city": c.id, "item": item, "price": price})
	Visibility.recompute(self, c.owner)


## Объект производства из действия: {"kind", "id"} и, для районов и их зданий, "tile".
static func _item_from(action: Dictionary) -> Dictionary:
	var item := {"kind": str(action.get("kind", "")), "id": str(action.get("id", ""))}
	if action.has("tile") and int(action["tile"]) >= 0:
		item["tile"] = int(action["tile"])
	return item


func _act_set_doctrine(action: Dictionary, events: Array) -> void:
	var c := _own_city(action, events)
	if c == null:
		return
	var doctrine := str(action.get("doctrine", ""))
	var err := CityLife.set_doctrine_error(self, c, doctrine)
	if err != "":
		events.append(_error(err))
		return
	CityLife.set_doctrine(self, c, doctrine)
	events.append({"type": "city_updated", "city": c.id})


func _act_buy_tile(action: Dictionary, events: Array) -> void:
	var c := _own_city(action, events)
	if c == null:
		return
	var tile := int(action.get("tile", -1))
	if not state.map.grid.is_valid_index(tile):
		events.append(_error("Нет такой клетки"))
		return
	var err := CityRules.tile_purchase_error(self, c, tile)
	if err != "":
		events.append(_error(err))
		return
	state.player(c.owner).treasury -= CityRules.tile_purchase_cost(self, c, tile)
	CityRules.claim_tile(self, c, tile)
	CityRules.assign_citizens(self, c)
	events.append({"type": "border_grew", "city": c.id, "tile": tile})
	Visibility.recompute(self, c.owner)


func _act_set_research(action: Dictionary, events: Array) -> void:
	var kind: String = action.get("kind", "tech")
	var err := EmpireRules.set_research(self, state.current_player, kind, str(action.get("id", "")))
	if err != "":
		events.append(_error(err))
		return
	events.append({"type": "research_changed", "player": state.current_player, "kind": kind})


func _after_combat(events: Array) -> void:
	for e in events:
		if e["type"] == "city_captured" or e["type"] == "city_destroyed":
			TradeRules.cancel_invalid(self, events)
			Visibility.recompute(self, state.current_player)
			return


func _act_start_trade(action: Dictionary, events: Array) -> void:
	var unit := _own_unit(action, events)
	if unit == null:
		return
	var error := TradeRules.start_error(self, unit)
	if error != "":
		events.append(_error(error))
		return
	var route := TradeRules.plan(self, state.city_at(unit.tile), state.city(int(action.get("destination", -1))))
	if route.is_empty():
		events.append(_error("В этот город нельзя проложить маршрут"))
		return
	TradeRules.start(unit, route, events)


## Юнит вошёл в клетку: лагерь варваров, племенное поселение.
func on_unit_entered(u: Unit, events: Array) -> void:
	Barbarians.on_enter(self, u, events)


func _act_skip_unit(action: Dictionary, events: Array) -> void:
	var u := _own_unit(action, events)
	if u == null:
		return
	u.moves_left = 0.0
	u.orders = {}
	events.append({"type": "unit_updated", "unit": u.id})


func _act_move_unit(action: Dictionary, events: Array) -> void:
	var u := _own_unit(action, events)
	if u == null:
		return
	var target := int(action.get("target", -1))
	var path := Pathfinder.find_path(self, u, target)
	if path.is_empty():
		events.append(_error("Туда нельзя пройти"))
		return
	u.orders = {"type": "move", "target": target}
	_continue_move(u, events, path)


## После каждого шага туман может открыть препятствие. Начальный путь уже проверен при выдаче приказа.
func _continue_move(u: Unit, events: Array, path: Array[Pathfinder.Step] = []) -> void:
	if u.orders.get("type", "") != "move":
		return
	var target: int = u.orders["target"]
	var first_step := true
	while u.moves_left > 0.0 and u.tile != target:
		if path.is_empty():
			path = Pathfinder.find_path(self, u, target)
		if path.is_empty():
			u.orders = {}
			events.append({"type": "unit_blocked", "unit": u.id})
			return
		var next: Pathfinder.Step = path[0]
		if next.turn > 0:
			return   # дальше — в следующий ход
		# Проверка по фактическому состоянию мира (а не по знаниям игрока).
		var final := path.size() == 1 or (path.size() > 1 and path[1].turn > 0)
		if not Movement.occupancy_allows(self, u, next.tile, final):
			u.orders = {}
			events.append({"type": "unit_blocked", "unit": u.id})
			return
		var left := Movement.moves_after_step(self, u, u.tile, next.tile, u.moves_left)
		if left < 0.0:
			if not TreatyRules.border_allows(self, u, u.tile, next.tile):
				u.orders = {}
				events.append({"type": "unit_blocked", "unit": u.id})
			return
		# В уже разведанном тумане на пути может обнаружиться чужой отряд.
		var fog_ahead := false
		for step in path:
			if step.turn > 0:
				break
			if not state.player(u.owner).is_visible(step.tile):
				fog_ahead = true
				break
		var from := u.tile
		u.tile = next.tile
		u.moves_left = left
		u.acted = true
		u.fortify_turns = 0
		events.append({"type": "unit_moved", "unit": u.id, "from": from, "to": u.tile})
		var prior_events := events.size()
		on_unit_entered(u, events)
		# Награда за поселение может добавить ещё одного наблюдателя.
		var triggered := events.size() != prior_events
		var newly := Visibility.recompute(self, u.owner) if first_step or triggered \
			else Visibility.move_observer(self, u, from)
		first_step = false
		if newly:
			events.append({"type": "fog_changed", "player": u.owner})
		if fog_ahead or newly or triggered or not is_equal_approx(left, next.moves_left):
			path = []
		else:
			path.pop_front()
	if u.tile == target:
		u.orders = {}


func _act_end_turn(events: Array) -> void:
	var finished := state.current_player
	DemandRules.end_turn(self, finished, events)
	ReligiousConflictRules.end_turn(self, finished, events)
	CongressRules.end_turn(self, finished, events)
	events.append({"type": "turn_ended", "player": finished})
	var next := _next_alive_player(finished)
	if next <= finished:
		if not _advance_round(events):
			return
	state.current_player = next
	_begin_player_turn(next, events)
	if not state.result.is_empty():
		return
	# ИИ ходит сразу; управление возвращается, когда очередь дойдёт до человека.
	# Если людей нет (автоигра), за один вызов проходит не больше одного круга.
	var has_humans := false
	for p in state.players:
		if p.alive and not p.is_ai:
			has_humans = true
	var guard := 0
	while state.player(state.current_player).is_ai and guard < state.players.size():
		if not has_humans and next <= finished:
			break
		guard += 1
		AIPlayer.take_turn(self, state.current_player)
		if not state.result.is_empty():
			return
		var ai_id := state.current_player
		DemandRules.end_turn(self, ai_id, events)
		ReligiousConflictRules.end_turn(self, ai_id, events)
		CongressRules.end_turn(self, ai_id, events)
		events.append({"type": "turn_ended", "player": ai_id})
		var n2 := _next_alive_player(ai_id)
		if n2 <= ai_id:
			if not _advance_round(events):
				return
			if not has_humans:
				state.current_player = n2
				_begin_player_turn(n2, events)
				break
		state.current_player = n2
		_begin_player_turn(n2, events)
		if not state.result.is_empty():
			return


func _advance_round(events: Array) -> bool:
	_barbarian_phase(events)
	VictoryRules.check_capitals(self, events)
	if not state.result.is_empty():
		return false
	DemandRules.close_round(self, events)
	ReligiousConflictRules.close_round(self)
	TreatyRules.close_round(self, events)
	ReligionRules.process_round(self)
	ScienceRules.process_round(self, events)
	CultureRules.process_round(self)
	VictoryRules.check_religion(self, events)
	VictoryRules.check_science(self, events)
	VictoryRules.check_culture(self, events)
	VictoryRules.check_turn_limit(self, events)
	if not state.result.is_empty():
		return false
	DiplomacyRules.close_round(self, events)
	CongressRules.apply_commerce_effects(self, events)
	CongressRules.close_round(self, events)
	state.turn += 1
	events.append({"type": "new_round", "turn": state.turn})
	return true


## Ход варваров — после всех держав, раз в круг (ГДД 2).
func _barbarian_phase(events: Array) -> void:
	var barb := state.barbarian_id()
	if barb < 0:
		return
	var saved := state.current_player
	state.current_player = barb
	Barbarians.take_turn(self, events)
	state.current_player = saved


func _next_alive_player(from: int) -> int:
	var n := state.players.size()
	for k in range(1, n + 1):
		var cand := (from + k) % n
		if state.players[cand].alive and not state.players[cand].is_barbarian:
			return cand
	return from


## Начало хода игрока (ГДД 2): доходы державы, города (рост, границы, производство),
## восстановление ОД, исполнение постоянных приказов, пересчёт видимости.
func _begin_player_turn(pid: int, events: Array) -> void:
	TradeRules.cancel_invalid(self, events)
	var treasury_before := state.player(pid).treasury
	var income_before := FinanceRules.economic_income(self, pid)
	EmpireRules.process_turn_start(self, pid, events)
	TradeRules.advance(self, pid, events)
	FinanceRules.begin_turn(self, pid, events, treasury_before < 0.0 or treasury_before + income_before < 0.0)
	VictoryRules.check_finance(self, pid, events)
	if not state.result.is_empty():
		return
	UnitRules.process_units_turn_start(self, pid, events)
	TreatyRules.process_withdrawal(self, pid, events)
	for u in state.units_of(pid):
		u.moves_left = Movement.max_moves(self, u) if u.trade_route.is_empty() else 0.0
		u.acted = false
	for u in state.units_of(pid):
		_continue_move(u, events)
	Visibility.recompute(self, pid)
	events.append({"type": "turn_started", "player": pid, "turn": state.turn})


# --- Запросы для интерфейса ------------------------------------------------------------

## Юниты текущего игрока, которым нужен приказ (есть ОД и нет постоянного приказа).
func units_needing_orders(pid: int) -> Array[Unit]:
	var result: Array[Unit] = []
	for u in state.units_of(pid):
		if u.moves_left > 0.0 and u.orders.is_empty() and u.trade_route.is_empty():
			result.append(u)
	return result
