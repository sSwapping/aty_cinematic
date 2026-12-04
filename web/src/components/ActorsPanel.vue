<script setup>
// Actors: add, pick one or several, move them, give them an emote.
// Several picked at once: they move together (mouse placing keeps the formation) and an emote
// goes to all of them, or a mix is dealt out so a crowd does not move in step.
import { computed, ref, watch } from 'vue'
import { useSession } from '@/stores/session'
import { useProject } from '@/stores/project'
import { useUi } from '@/stores/ui'
import { fetchNui, sendThrottled } from '@/utils/nui'
import { moveLength, moveTime } from '@/utils/motion'
import { t } from '@/locale'
import Icon from './ui/Icon.vue'
import UiToggle from './ui/UiToggle.vue'
import UiSlider from './ui/UiSlider.vue'

const session = useSession()
const project = useProject()
const ui = useUi()

// add ------------------------------------------------------------------------------------------
const addKind = ref('ped') // ped | vehicle | prop
const query = ref('')
const results = ref([])
const useMyCar = ref(false)
const full = computed(() => project.actors.length >= session.config.actors.max)

let qTimer = null
async function runLookup(kind, q, target) {
  const res = await fetchNui('lookup', { kind, q })
  target.value = res.ok ? res.items : []
}
watch([query, addKind], () => {
  clearTimeout(qTimer)
  qTimer = setTimeout(() => runLookup(addKind.value, query.value, results), 150)
})
runLookup('ped', '', results)

async function add(kind, model) {
  const res = await fetchNui('actorAdd', { kind, model, useMyCar: kind === 'vehicle' && useMyCar.value })
  if (res.ok && res.id) ui.selectActors([res.id])
}

// selection ------------------------------------------------------------------------------------
const ids = computed(() => ui.selActorIds.filter((id) => project.actors.some((a) => a.id === id)))
const selected = computed(() => project.actors.filter((a) => ids.value.includes(a.id)))
const sel = computed(() => (selected.value.length === 1 ? selected.value[0] : null))
const isPerson = (a) => a.kind === 'ped' || a.kind === 'clone'
const peds = computed(() => selected.value.filter(isPerson))
const props = computed(() => selected.value.filter((a) => a.kind === 'prop'))
const movable = computed(() => selected.value.filter((a) => a.kind !== 'prop'))
// a prop the game's physics may move while a shot is recorded (it can be knocked over)
const setDyn = (v) => props.value.forEach((a) => fetchNui('actorUpdate', { id: a.id, patch: { dyn: v } }))

function toggle(id) {
  ui.selectActors(ids.value.includes(id) ? ids.value.filter((x) => x !== id) : [...ids.value, id])
}
// plain click = only this one; Ctrl / Shift + click = add or remove it
function pick(a, e) {
  if (e.ctrlKey || e.shiftKey || e.metaKey) toggle(a.id)
  else ui.selectActors([a.id])
}
const selectAll = () => ui.selectActors(project.actors.map((a) => a.id))
const selectNone = () => ui.selectActors([])

const gizmoOn = computed(() => !!sel.value && session.state.gizmo && session.state.gizmo.active && session.state.gizmo.id === sel.value.id)
const placing = computed(() => !!session.state.placer && ids.value.includes(session.state.placer))
const placeWithMouse = () => fetchNui('actorDrop', { ids: ids.value })
async function removeSelected() {
  await fetchNui('actorsDelete', { ids: ids.value })
  ui.selectActors([])
}

// motion during a shot ----------------------------------------------------------------------
// A destination makes an actor walk / drive there when the shot plays from its start. Picked with
// the mouse for the whole selection (the formation is kept); the settings below go to everyone
// picked who has a destination.
const movers = computed(() => selected.value.filter((a) => a.move))
const movePeds = computed(() => movers.value.filter(isPerson))
const moveCars = computed(() => movers.value.filter((a) => a.kind === 'vehicle'))
const lead = computed(() => movers.value[0] || null)
const picking = computed(() => !!session.state.picker && ids.value.includes(session.state.picker))
const moveSummary = computed(() => {
  if (!movers.value.length) return ''
  if (movers.value.length > 1) return t('move_n', movers.value.length)
  return t('move_sum', Math.round(moveLength(lead.value, project.actors)), moveTime(lead.value, project.actors).toFixed(1))
})
const pickDest = () => fetchNui('movePick', { ids: movable.value.map((a) => a.id) })
// only = the actors a setting is for (following the road is for vehicles); default: every mover
function setMove(patch, throttle, only) {
  const who = only || movers.value
  const list = who.map((a) => a.id)
  project.markEdit()
  for (const a of who) Object.assign(a.move, patch)
  if (throttle) sendThrottled('actors_move', 'actorsMove', { ids: list, patch })
  else fetchNui('actorsMove', { ids: list, patch })
}
const clearMove = () => fetchNui('actorsMove', { ids: movers.value.map((a) => a.id), clear: true })
const togglePreview = () => fetchNui(session.state.motion ? 'moveReset' : 'movePreview')

// recorded performance of the current shot ------------------------------------------------------
const take = computed(() => (project.shot && project.shot.take) || null)
const recording = computed(() => !!session.state.take)
const canTake = computed(() => !!project.shot && project.shot.keys.length >= 2 && !session.state.playing && !session.state.preloading)
const performable = computed(() => !!sel.value && sel.value.kind !== 'prop' && !sel.value.seat && !sel.value.hidden)
const takeSummary = computed(() => (take.value ? t('take_sum', take.value.len.toFixed(1), take.value.ids.length) : t('take_none')))
const takeHint = computed(() => (!canTake.value && !recording.value && project.shot && project.shot.keys.length < 2 ? t('take_need_keys') : take.value ? t('take_hint_on') : t('take_hint')))
const record = (mode) => fetchNui('takeRecord', { mode, id: mode === 'perform' && sel.value ? sel.value.id : undefined })

// in the picture or not; seats in a vehicle actor ---------------------------------------------
const allHidden = computed(() => selected.value.length > 0 && selected.value.every((a) => a.hidden))
const toggleHidden = () => fetchNui('actorsHidden', { ids: ids.value, on: !allHidden.value })
const tagOf = (a) => (a.hidden ? t('tag_hidden') : a.seat ? t('tag_seat') : a.model || a.kind)
const cars = computed(() => project.actors.filter((a) => a.kind === 'vehicle'))
const seatCar = ref('')
// the vehicle the seat buttons are for: the one picked, else the one somebody already sits in
const carId = computed(() => {
  if (cars.value.some((c) => c.id === seatCar.value)) return seatCar.value
  const seated = peds.value.find((a) => a.seat && cars.value.some((c) => c.id === a.seat.veh))
  return seated ? seated.seat.veh : cars.value[0] ? cars.value[0].id : ''
})
const SEAT_LIST = [{ idx: -1, label: 'seat_driver' }, { idx: 0, label: 'seat_front' }, { idx: 1, label: 'seat_rear_l' }, { idx: 2, label: 'seat_rear_r' }]
const seatOn = (idx) => peds.value.some((a) => a.seat && a.seat.veh === carId.value && a.seat.idx === idx)
const seatIn = (idx) => fetchNui('actorsSeat', { ids: peds.value.map((a) => a.id), veh: carId.value, seat: idx })
const seatOut = () => fetchNui('actorsSeat', { ids: peds.value.filter((a) => a.seat).map((a) => a.id), veh: false })

// emotes ---------------------------------------------------------------------------------------
const CATS = ['all', 'idle', 'talk', 'gesture', 'phone', 'smoke', 'party', 'crowd', 'police', 'work', 'sport', 'sit']
const emotes = ref([])
const emoteQuery = ref('')
const emoteCat = ref('all')
const dict = ref('')
const clip = ref('')
runLookup('anim', '', emotes)

const shown = computed(() => {
  const q = emoteQuery.value.trim().toLowerCase()
  return emotes.value.filter((e) => (emoteCat.value === 'all' || e.cat === emoteCat.value) && (!q || e.label.toLowerCase().includes(q)))
})
const cats = computed(() => CATS.filter((c) => c === 'all' || emotes.value.some((e) => e.cat === c)))
const item = (e) => (e.kind === 'scenario' ? { kind: 'scenario', name: e.name } : { kind: 'anim', dict: e.dict, name: e.name, flag: e.flag })
const does = (a, e) => (e.kind === 'scenario' ? a.scenario === e.name : !!a.anim && a.anim.dict === e.dict && a.anim.name === e.name)
const isOn = (e) => peds.value.length > 0 && peds.value.every((a) => does(a, e))
const pedIds = () => peds.value.map((a) => a.id)

const play = (e) => fetchNui('actorsAnim', { ids: pedIds(), items: [item(e)] })
const stop = () => fetchNui('actorsAnim', { ids: pedIds(), clear: true })
// a different emote of the list on show for everyone: a crowd that does not move in step
function mix() {
  const pool = [...shown.value]
  for (let i = pool.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1))
    ;[pool[i], pool[j]] = [pool[j], pool[i]]
  }
  if (pool.length) fetchNui('actorsAnim', { ids: pedIds(), items: pool.slice(0, Math.max(peds.value.length, 1)).map(item) })
}
function playCustom() {
  if (!dict.value || !clip.value) return
  fetchNui('actorsAnim', { ids: pedIds(), items: [{ kind: 'anim', dict: dict.value.trim(), name: clip.value.trim(), flag: 1 }] })
}
// two-person emotes (hug, handshake): exactly two people. The one picked first stays where it is,
// the other steps in front of it.
const shared = ref([])
const pairScale = ref(1)
runLookup('shared', '', shared)
const picked = computed(() => ids.value.map((id) => project.actors.find((a) => a.id === id)).filter((a) => a && isPerson(a)))
const half = (a, c) => !!a.anim && a.anim.dict === c.dict && a.anim.name === c.name
const pairOn = (s) => {
  const [x, y] = picked.value
  if (!x || !y || x.pair !== y.id) return false
  return (half(x, s.a) && half(y, s.b)) || (half(x, s.b) && half(y, s.a))
}
const playShared = (s) => fetchNui('actorsPair', { ids: picked.value.map((a) => a.id), id: s.id, scale: pairScale.value })

const current = computed(() => {
  const a = sel.value
  if (!a || !isPerson(a)) return ''
  const known = emotes.value.find((e) => does(a, e))
  if (known) return known.label
  if (a.anim) return a.anim.dict + ' / ' + a.anim.name
  return a.scenario || t('none')
})
</script>

<template>
  <div class="p-body">
    <div class="blk">
      <div class="blk-head">{{ t('add_actor') }}<span class="v">{{ project.actors.length }} / {{ session.config.actors.max }}</span></div>
      <div class="pill-group">
        <button :class="{ on: addKind === 'ped' }" @click="addKind = 'ped'">{{ t('ped') }}</button>
        <button :class="{ on: addKind === 'vehicle' }" @click="addKind = 'vehicle'">{{ t('vehicle') }}</button>
        <button :class="{ on: addKind === 'prop' }" @click="addKind = 'prop'">{{ t('prop') }}</button>
      </div>
      <UiToggle v-if="addKind === 'vehicle'" v-model="useMyCar" :label="t('use_my_car')" />
      <input v-model="query" class="cine-input" :placeholder="t('search')" />
      <span v-if="addKind === 'prop'" class="mini">{{ t('prop_search_hint') }}</span>
      <div class="picker-list">
        <div v-for="m in results" :key="m.name || m" class="item" @click="!full && add(addKind, m.name || m)">
          <span class="t">{{ m.label || m }}</span><span v-if="m.label" class="s">{{ m.name }}</span><Icon name="plus" :size="12" />
        </div>
        <div v-if="!results.length" class="mini">{{ t('no_results') }}</div>
      </div>
      <button class="ui-btn small ghost" :disabled="full" @click="add('clone')">{{ t('clone_me') }}</button>
      <UiToggle :model-value="session.state.showPlayer === true" :label="t('show_me')" @update:model-value="(v) => fetchNui('setShowPlayer', { on: v })" />
      <span v-if="session.state.showPlayer" class="mini">{{ t('show_me_hint') }}</span>
    </div>

    <div class="blk">
      <div class="blk-head">{{ t('actors') }}<span v-if="ids.length > 1" class="v">{{ t('n_selected', ids.length) }}</span></div>
      <div v-if="!project.actors.length" class="empty">{{ t('no_actors') }}</div>
      <template v-else>
        <template v-if="project.shot">
          <UiToggle :model-value="!!project.shot.layout" :label="t('own_staging')" @update:model-value="(v) => fetchNui('shotLayout', { id: project.shot.id, on: v })" />
          <span v-if="project.shot.layout" class="mini">{{ t('own_staging_hint') }}</span>
        </template>
        <div class="row">
          <button class="opt plain" @click="selectAll">{{ t('select_all') }}</button>
          <button class="opt plain" :disabled="!ids.length" @click="selectNone">{{ t('select_none') }}</button>
          <span class="mini grow hint-right">{{ t('multi_hint') }}</span>
        </div>
        <div class="list">
          <div v-for="a in project.actors" :key="a.id" class="item" :class="{ sel: ids.includes(a.id) }" @click="pick(a, $event)">
            <button class="check" :class="{ on: ids.includes(a.id) }" role="checkbox" :aria-checked="ids.includes(a.id)" :aria-label="a.name" @click.stop="toggle(a.id)" />
            <span class="t">{{ a.name }}</span><span class="s">{{ tagOf(a) }}</span>
          </div>
        </div>
      </template>
    </div>

    <div v-if="project.shot && project.actors.length" class="blk">
      <div class="blk-head">{{ t('take') }}<span class="v">{{ takeSummary }}</span></div>
      <div v-if="recording" class="row wrap">
        <button class="ui-btn small danger" @click="fetchNui('takeStop')"><Icon name="stop" :size="10" />{{ t('take_stop') }}</button>
      </div>
      <div v-else class="row wrap">
        <button class="ui-btn small accent" :disabled="!canTake" :title="t('take_tip_actors')" @click="record('actors')"><Icon name="record" :size="10" />{{ t('take_actors') }}</button>
        <button class="ui-btn small ghost" :disabled="!canTake || !performable" :title="t('take_tip_perform')" @click="record('perform')">{{ t('take_perform') }}</button>
        <button class="ui-btn small ghost" :disabled="!canTake || full" :title="t('take_tip_world')" @click="record('world')">{{ t('take_world') }}</button>
        <button v-if="take" class="ui-btn small danger" @click="fetchNui('takeDelete', { id: project.shot.id })"><Icon name="trash" :size="12" />{{ t('take_delete') }}</button>
      </div>
      <span class="mini">{{ takeHint }}</span>
      <span v-if="!recording && canTake && !performable" class="mini">{{ t('take_tip_perform') }}</span>
    </div>

    <div v-if="selected.length" class="blk">
      <div class="blk-head">{{ sel ? sel.name : t('n_selected', selected.length) }}</div>
      <div v-if="sel" class="row wrap">
        <button v-if="!sel.seat" class="ui-btn small" :class="gizmoOn ? 'accent' : 'ghost'" @click="fetchNui('actorPlace', { id: sel.id })"><Icon name="target" :size="12" />{{ t('place') }}</button>
        <button v-if="!sel.seat" class="ui-btn small" :class="placing ? 'accent' : 'ghost'" @click="placeWithMouse">{{ t('place_look') }}</button>
        <button v-if="!sel.seat" class="ui-btn small ghost" @click="fetchNui('actorDropAtCamera', { id: sel.id })">{{ t('drop_camera') }}</button>
        <button class="ui-btn small ghost" @click="fetchNui('setRig', { rig: 'orbit', target: sel.id })">{{ t('orbit_this') }}</button>
        <button class="ui-btn small ghost" @click="fetchNui('setRig', { rig: 'follow', target: sel.id })">{{ t('follow_this') }}</button>
        <button class="ui-btn small" :class="allHidden ? 'accent' : 'ghost'" @click="toggleHidden"><Icon name="eye" :size="12" />{{ allHidden ? t('show_actor') : t('hide_actor') }}</button>
        <button class="ui-btn small danger" @click="removeSelected"><Icon name="trash" :size="12" />{{ t('delete') }}</button>
      </div>
      <div v-else class="row wrap">
        <button class="ui-btn small" :class="placing ? 'accent' : 'ghost'" @click="placeWithMouse">{{ t('move_group') }}</button>
        <button class="ui-btn small" :class="allHidden ? 'accent' : 'ghost'" @click="toggleHidden"><Icon name="eye" :size="12" />{{ allHidden ? t('show_actor') : t('hide_actor') }}</button>
        <button class="ui-btn small danger" @click="removeSelected"><Icon name="trash" :size="12" />{{ t('delete_n', selected.length) }}</button>
      </div>
      <span v-if="!sel" class="mini">{{ t('move_group_hint') }}</span>
      <template v-if="props.length">
        <UiToggle :model-value="props.every((a) => a.dyn)" :label="t('prop_dyn')" @update:model-value="setDyn" />
        <span class="mini">{{ t('prop_dyn_hint') }}</span>
      </template>
    </div>

    <div v-if="movable.length" class="blk">
      <div class="blk-head">{{ t('motion') }}<span class="v">{{ moveSummary }}</span></div>
      <div class="row wrap">
        <button class="ui-btn small" :class="picking ? 'accent' : 'ghost'" @click="pickDest"><Icon name="target" :size="12" />{{ movers.length ? t('move_change') : t('move_pick') }}</button>
        <template v-if="movers.length">
          <button class="ui-btn small" :class="session.state.motion ? 'accent' : 'ghost'" @click="togglePreview"><Icon :name="session.state.motion ? 'stop' : 'play'" :size="10" />{{ session.state.motion ? t('move_reset') : t('move_preview') }}</button>
          <button class="ui-btn small ghost" @click="clearMove">{{ t('move_clear') }}</button>
        </template>
      </div>
      <template v-if="lead">
        <div v-if="movePeds.length" class="pill-group">
          <button v-for="g in ['walk', 'run', 'sprint']" :key="g" :class="{ on: movePeds.every((a) => a.move.gait === g) }" @click="setMove({ gait: g })">{{ t('gait_' + g) }}</button>
        </div>
        <UiSlider v-if="moveCars.length" :model-value="moveCars[0].move.speed" :min="5" :max="200" :step="5" :label="t('move_speed')" :display="(v) => Math.round(v) + ' km/h'" @update:model-value="(v) => setMove({ speed: v }, true)" />
        <UiSlider :model-value="lead.move.delay" :min="0" :max="30" :step="0.1" :label="t('move_delay')" :display="(v) => v.toFixed(1) + ' s'" @update:model-value="(v) => setMove({ delay: v }, true)" />
        <div class="pill-group">
          <button :class="{ on: movers.every((a) => a.move.path === 'avoid') }" @click="setMove({ path: 'avoid' })">{{ t('path_avoid') }}</button>
          <button :class="{ on: movers.every((a) => a.move.path === 'direct') }" @click="setMove({ path: 'direct' })">{{ t('path_direct') }}</button>
          <button v-if="moveCars.length" :class="{ on: moveCars.every((a) => a.move.path === 'road') }" @click="setMove({ path: 'road' }, false, moveCars)">{{ t('path_road') }}</button>
        </div>
      </template>
      <span class="mini">{{ lead ? t('move_hint_on') : t('move_hint') }}</span>
    </div>

    <div v-if="peds.length && cars.length" class="blk">
      <div class="blk-head">{{ t('seat') }}<span class="v">{{ cars.length > 1 ? '' : cars[0].name }}</span></div>
      <div v-if="cars.length > 1" class="row wrap chips">
        <button v-for="c in cars" :key="c.id" class="opt plain" :class="{ on: carId === c.id }" @click="seatCar = c.id">{{ c.name }}</button>
      </div>
      <div class="pill-group">
        <button v-for="s in SEAT_LIST" :key="s.idx" :class="{ on: seatOn(s.idx) }" @click="seatIn(s.idx)">{{ t(s.label) }}</button>
      </div>
      <button v-if="peds.some((a) => a.seat)" class="ui-btn small ghost" @click="seatOut">{{ t('seat_out') }}</button>
      <span class="mini">{{ t('seat_hint') }}</span>
    </div>

    <div v-if="picked.length === 2" class="blk">
      <div class="blk-head">{{ t('shared_emotes') }}<span class="v">{{ picked[0].name }} + {{ picked[1].name }}</span></div>
      <div class="emote-grid">
        <button v-for="s in shared" :key="s.id" class="emote" :class="{ on: pairOn(s) }" :title="s.a.dict + ' / ' + s.a.name" @click="playShared(s)">
          <Icon :name="'em_' + s.icon" :size="22" /><span>{{ s.label }}</span>
        </button>
      </div>
      <UiSlider v-model="pairScale" :min="0.6" :max="1.6" :step="0.05" :label="t('shared_gap')" :display="(v) => '×' + v.toFixed(2)" />
      <span class="mini">{{ t('shared_hint') }}</span>
    </div>

    <div v-if="peds.length" class="blk">
      <div class="blk-head">{{ t('emotes') }}<span class="v">{{ sel ? current : t('n_peds', peds.length) }}</span></div>
      <span v-if="picked.length !== 2" class="mini">{{ t('shared_need_two') }}</span>
      <input v-model="emoteQuery" class="cine-input" :placeholder="t('search')" />
      <div class="row wrap chips">
        <button v-for="c in cats" :key="c" class="opt plain" :class="{ on: emoteCat === c }" @click="emoteCat = c">{{ t('emc_' + c) }}</button>
      </div>
      <div class="emote-grid">
        <button v-for="e in shown" :key="e.id" class="emote" :class="{ on: isOn(e) }" :title="e.kind === 'scenario' ? e.name : e.dict + ' / ' + e.name" @click="play(e)">
          <Icon :name="'em_' + e.icon" :size="22" /><span>{{ e.label }}</span>
        </button>
        <div v-if="!shown.length" class="mini">{{ t('no_results') }}</div>
      </div>
      <div class="row">
        <button v-if="peds.length > 1" class="ui-btn small ghost grow" @click="mix">{{ t('emote_mix') }}</button>
        <button class="ui-btn small ghost grow" @click="stop">{{ t('emote_stop') }}</button>
      </div>
      <span class="field-label">{{ t('emote_custom') }}</span>
      <div class="row">
        <input v-model="dict" class="cine-input" :placeholder="t('anim_dict')" />
        <input v-model="clip" class="cine-input" :placeholder="t('anim_clip')" />
      </div>
      <button class="ui-btn small ghost" :disabled="!dict || !clip" @click="playCustom">{{ t('play_anim') }}</button>
    </div>
  </div>
</template>
