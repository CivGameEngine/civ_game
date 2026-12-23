class_name Visibility
extends RefCounted
## Туман войны и линии обзора (ГДД 3.1).
##
## Высота препятствия клетки = высота рельефа (холмы 1, горы 3) + добавка
## особенности (лес/джунгли +1). Клетка видна, если все промежуточные клетки
## линии обзора имеют высоту препятствия не больше высоты наблюдателя
## (на равнине 0, на холме 1). Соседние клетки видны всегда.


static func observer_height(game: Game, tile: int) -> int:
	var map := game.state.map
	if map.is_mountain(tile):
		return int(game.data.relief["MOUNTAIN"].get("sight_height", 3))
	if map.is_hills(tile):
		return int(game.data.relief["HILLS"].get("sight_height", 1))
	return 0


static func obstruction_height(game: Game, tile: int) -> int:
	var map := game.state.map
	var h := 0
	if map.is_mountain(tile):
		h = int(game.data.relief["MOUNTAIN"].get("sight_height", 3))
	elif map.is_hills(tile):
		h = int(game.data.relief["HILLS"].get("sight_height", 1))
	h += int(map.feature_def(tile).get("sight_add", 0))
	return h


static func visible_tiles(game: Game, from: int, sight: int) -> PackedInt32Array:
	var grid := game.state.map.grid
	var eye := observer_height(game, from)
	var result := PackedInt32Array()
	for t in grid.tiles_in_radius(from, sight):
		if grid.distance(from, t) <= 1 or _line_clear(game, from, t, eye):
			result.append(t)
	return result


static func has_line_of_sight(game: Game, from: int, to: int) -> bool:
	return _line_clear(game, from, to, observer_height(game, from))


static func _line_clear(game: Game, from: int, to: int, eye: int) -> bool:
	var grid := game.state.map.grid
	# Линия может проходить ровно по ребру — проверяем оба варианта округления.
	for nudge in [1, -1]:
		var clear := true
		for mid in grid.line_between(from, to, nudge):
			if obstruction_height(game, mid) > eye:
				clear = false
				break
		if clear:
			return true
	return false


static func unit_sight(game: Game, unit: Unit) -> int:
	var base := int(game.data.unit_def(unit.type).get("sight", game.data.const_value("unit_default_sight")))
	return base + Combat.promo_stat(game, unit, "sight", {})


## Полный пересчёт видимости игрока; разведанные клетки накапливаются.
## Возвращает true, если появились новые разведанные клетки.
static func recompute(game: Game, player_id: int) -> bool:
	var p := game.state.player(player_id)
	p.visible_count.fill(0)
	var newly := false
	var eyes: Array[PackedInt32Array] = []
	for u in game.state.units_of(player_id):
		eyes.append(visible_tiles(game, u.tile, unit_sight(game, u)))
	# Город видит свою территорию и окрестности центра.
	var city_sight: int = int(game.data.const_value("city_sight", 3))
	var map := game.state.map
	for city in game.state.cities_of(player_id):
		eyes.append(visible_tiles(game, city.tile, city_sight))
		var own := PackedInt32Array()
		for t in map.grid.tiles_in_radius(city.tile, int(game.data.const_value("city_border_radius", 5))):
			if map.owner_city[t] == city.id:
				own.append(t)
		eyes.append(own)
	for tiles in eyes:
		if _add_vision(p, tiles):
			newly = true
	_check_contacts(game, p)
	return newly


## Внутри одного приказа меняется только обзор движущегося отряда.
static func move_observer(game: Game, unit: Unit, from: int) -> bool:
	var p := game.state.player(unit.owner)
	var sight := unit_sight(game, unit)
	for tile in visible_tiles(game, from, sight):
		p.visible_count[tile] -= 1
	var newly := _add_vision(p, visible_tiles(game, unit.tile, sight))
	_check_contacts(game, p)
	return newly


static func _add_vision(p: Player, tiles: PackedInt32Array) -> bool:
	var newly := false
	for tile in tiles:
		p.visible_count[tile] += 1
		if not p.is_revealed(tile):
			p.revealed[tile] = Player.FOG_REVEALED
			newly = true
	return newly


static func _check_contacts(game: Game, p: Player) -> void:
	var player_id := p.id
	if not p.is_barbarian:
		for id in game.state.units:
			var u: Unit = game.state.units[id]
			if u.owner != player_id and p.is_visible(u.tile):
				_meet(game, player_id, u.owner)
		for cid in game.state.cities:
			var c: City = game.state.cities[cid]
			if c.owner != player_id and p.is_visible(c.tile):
				_meet(game, player_id, c.owner)


static func _meet(game: Game, a: int, b: int) -> void:
	var pa := game.state.player(a)
	var pb := game.state.player(b)
	if pb.is_barbarian or pa.met.has(b):
		return
	pa.met[b] = true
	pb.met[a] = true
