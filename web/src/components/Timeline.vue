<script setup>
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useSession } from '@/stores/session'
import { useProject } from '@/stores/project'
import { useUi } from '@/stores/ui'
import { fetchNui, sendThrottled } from '@/utils/nui'
import { moveStart, moveTime } from '@/utils/motion'
import { t } from '@/locale'
import Icon from './ui/Icon.vue'

const session = useSession()
const project = useProject()
const ui = useUi()

const scroller = ref(null)
const canvas = ref(null)
const editingShot = ref(null)
const editName = ref('')

const shot = computed(() => project.shot)
const keys = computed(() => (shot.value ? shot.value.keys : []))
const envKeys = computed(() => keys.value.filter((k) => k.env && Object.keys(k.env).length))
const movers = computed(() => project.actors.filter((a) => a.move && !a.hidden))
const px = computed(() => ui.pxPerSec)
const width = computed(() => Math.max(600, (project.duration + 12) * px.value))
const playing = computed(() => session.state.playing || session.state.preloading)

// playhead (a drag keeps its own value so the echo from Lua cannot fight the pointer)
const dragHead = ref(null)
const headT = computed(() => (dragHead.value !== null ? dragHead.value : session.playhead.t))
// time shown above whatever is being dragged (playhead, key, actor bar)
const dragT = ref(null)
const bubbleT = computed(() => (dragHead.value !== null ? dragHead.value : dragT.value))

const step = computed(() => (px.value >= 80 ? 1 : px.value >= 35 ? 2 : px.value >= 18 ? 5 : 10))
const ticks = computed(() => {
  const out = []
  const total = Math.ceil(width.value / px.value)
  for (let s = 0; s <= total; s += step.value) out.push(s)
  return out
})
const fmtTime = (v) => {
  const m = Math.floor(v / 60)
  return String(m).padStart(2, '0') + ':' + (v - m * 60).toFixed(2).padStart(5, '0')
}

function tRaw(e) {
  const r = canvas.value.getBoundingClientRect()
  return Math.max(0, (e.clientX - r.left) / px.value)
}
const tFromEvent = (e) => Math.round(tRaw(e) * 20) / 20
// the playhead catches a keyframe that is a few pixels away (hold Alt to pass it freely)
function headFromEvent(e) {
  const raw = tRaw(e)
  if (!e.altKey) {
    let best = null
    for (const k of keys.value) {
      const d = Math.abs(k.t - raw)
      if (d * px.value <= 6 && (best === null || d < Math.abs(best - raw))) best = k.t
    }
    if (best !== null) return best
  }
  return Math.round(raw * 20) / 20
}

// scrub
function rulerDown(e) {
  if (!shot.value) return
  e.currentTarget.setPointerCapture(e.pointerId)
  dragHead.value = headFromEvent(e)
  sendThrottled('scrub', 'scrub', { t: dragHead.value }, 33)
}
function rulerMove(e) {
  if (dragHead.value === null) return
  dragHead.value = headFromEvent(e)
  sendThrottled('scrub', 'scrub', { t: dragHead.value }, 33)
}
function rulerUp() {
  if (dragHead.value === null) return
  fetchNui('scrub', { t: dragHead.value })
  dragHead.value = null
}

// key drag. With Shift held when the drag starts, every later key moves along (ripple).
let drag = null
function keyDown(k, e) {
  ui.selKeyId = k.id
  e.currentTarget.setPointerCapture(e.pointerId)
  drag = { id: k.id, moved: false, ripple: e.shiftKey }
}
function keyMove(k, e) {
  if (!drag || drag.id !== k.id) return
  let nt = Math.round(tFromEvent(e) * 10) / 10 // snap 0.1 s
  if (drag.ripple) {
    const i = keys.value.indexOf(k)
    const prev = keys.value[i - 1]
    if (prev) nt = Math.max(nt, Math.ceil((prev.t + (prev.hold || 0) + 0.05) * 10) / 10)
    const delta = nt - k.t
    if (!delta) return
    drag.moved = true
    project.markEdit()
    for (let j = i; j < keys.value.length; j++) keys.value[j].t = Math.round((keys.value[j].t + delta) * 100) / 100
    dragT.value = nt
    sendThrottled('keyshift', 'keysShift', { shotId: shot.value.id, keyId: k.id, t: nt })
    return
  }
  if (nt === k.t) return
  drag.moved = true
  project.markEdit()
  k.t = nt
  dragT.value = nt
  sendThrottled('keydrag_' + k.id, 'keyUpdate', { shotId: shot.value.id, keyId: k.id, patch: { t: nt } })
}
function keyUp() {
  // a click (no drag) jumps the playhead and the camera to that key
  if (drag && !drag.moved && shot.value) fetchNui('keyGoto', { shotId: shot.value.id, keyId: drag.id })
  drag = null
  dragT.value = null
}

// actor bars: left edge = when the actor sets off, width = roughly how long it is under way.
// Drag a bar to change when it sets off; a click picks the actor.
let mdrag = null
function moveDown(a, e) {
  e.currentTarget.setPointerCapture(e.pointerId)
  mdrag = { id: a.id, x: e.clientX, from: a.move.delay, moved: false }
}
function moveMove(a, e) {
  if (!mdrag || mdrag.id !== a.id) return
  const nd = Math.min(600, Math.max(0, Math.round((mdrag.from + (e.clientX - mdrag.x) / px.value) * 10) / 10))
  if (nd === a.move.delay) return
  mdrag.moved = true
  project.markEdit()
  a.move.delay = nd
  dragT.value = nd
  sendThrottled('movedelay_' + a.id, 'actorsMove', { ids: [a.id], patch: { delay: nd } })
}
function moveUp(a) {
  if (mdrag && !mdrag.moved) {
    ui.selectActors([a.id])
    ui.panel = 'actors'
  }
  mdrag = null
  dragT.value = null
}
const startOf = (a) => moveStart(a, project.actors)
const timeOf = (a) => moveTime(a, project.actors)
const late = (a) => startOf(a) + timeOf(a) > project.duration + 0.05

// transport
function togglePlay() {
  if (!shot.value) return
  if (playing.value) fetchNui('pause')
  else fetchNui('play', { shotId: shot.value.id, from: session.state.scrub ? session.playhead.t : 0, loop: shot.value.loop })
}
function addKey() {
  if (!shot.value) return
  fetchNui('keyAdd', { shotId: shot.value.id, t: session.playhead.t })
}
// double-click on the empty camera lane: a keyframe of the current view at that time
function addKeyAt(e) {
  if (!shot.value) return
  fetchNui('keyAdd', { shotId: shot.value.id, t: Math.round(tRaw(e) * 10) / 10 })
}
// previous / next keyframe from the playhead
function reveal(time) {
  const el = scroller.value
  if (!el) return
  const x = time * px.value
  if (x < el.scrollLeft + 40 || x > el.scrollLeft + el.clientWidth - 40) el.scrollLeft = Math.max(0, x - el.clientWidth / 2)
}
function jump(dir) {
  if (!shot.value) return
  let target = null
  if (dir > 0) target = keys.value.find((k) => k.t > headT.value + 0.01) || null
  else for (const k of keys.value) if (k.t < headT.value - 0.01) target = k
  if (!target) return
  ui.selKeyId = target.id
  fetchNui('keyGoto', { shotId: shot.value.id, keyId: target.id })
  reveal(target.t)
}
// shot length: a new value stretches or squeezes every key, the move itself stays the same
function commitLength(e) {
  const v = parseFloat(String(e.target.value).replace(',', '.'))
  if (shot.value && v > 0 && Math.abs(v - project.duration) > 0.005) fetchNui('shotRetime', { id: shot.value.id, duration: v })
  else e.target.value = project.duration.toFixed(1)
}

// Delete / Backspace-free removal of the selected key (ignored while typing in a field)
function onKeydown(e) {
  if (e.key !== 'Delete' || !shot.value || !ui.selKeyId) return
  const tag = e.target && e.target.tagName
  if (tag === 'INPUT' || tag === 'TEXTAREA' || (e.target && e.target.isContentEditable)) return
  e.preventDefault()
  fetchNui('keyDelete', { shotId: shot.value.id, keyId: ui.selKeyId })
  ui.selKeyId = null
}
onMounted(() => window.addEventListener('keydown', onKeydown))
onBeforeUnmount(() => {
  window.removeEventListener('keydown', onKeydown)
  document.documentElement.style.removeProperty('--tl-extra')
})

// zoom: buttons, Ctrl + wheel (around the pointer), fit the shot to the width. Plain wheel scrolls.
function zoom(f) { ui.pxPerSec = Math.min(300, Math.max(8, ui.pxPerSec * f)) }
function onWheel(e) {
  const el = scroller.value
  if (!el) return
  if (e.ctrlKey) {
    const at = tRaw(e)
    const off = e.clientX - el.getBoundingClientRect().left
    zoom(e.deltaY < 0 ? 1.15 : 1 / 1.15)
    nextTick(() => { el.scrollLeft = Math.max(0, at * ui.pxPerSec - off) })
  } else {
    el.scrollLeft += Math.abs(e.deltaX) > Math.abs(e.deltaY) ? e.deltaX : e.deltaY
  }
}
function fit() {
  const el = scroller.value
  if (!el || project.duration <= 0) return
  ui.pxPerSec = Math.min(300, Math.max(8, (el.clientWidth - 60) / project.duration))
  el.scrollLeft = 0
}

// The first two actor bars fit in the panel as it is; more make it taller (the key inspector
// above it follows through the same variable).
watch(() => (shot.value ? movers.value.length : 0), (n) => {
  document.documentElement.style.setProperty('--tl-extra', Math.max(0, Math.min(n, 10) - 2) * 16 + 'px')
}, { immediate: true })

// shots
function startRename(s) { editingShot.value = s.id; editName.value = s.name }
function commitRename() {
  if (editingShot.value && editName.value.trim()) fetchNui('shotUpdate', { id: editingShot.value, patch: { name: editName.value.trim() } })
  editingShot.value = null
}
function selectShot(s) {
  ui.selKeyId = null
  fetchNui('shotSelect', { id: s.id })
}
</script>

<template>
  <div class="timeline glass ui-blocking">
    <div class="tl-top">
      <div class="tl-shots">
        <template v-for="s in project.doc ? project.doc.shots : []" :key="s.id">
          <input v-if="editingShot === s.id" v-model="editName" class="cine-input" style="width: 120px; height: 26px" @keydown.enter="commitRename" @keydown.esc="editingShot = null" @blur="commitRename" />
          <button v-else class="shot-tab" :class="{ on: s.id === session.state.shotId, own: !!s.layout }" :title="s.layout ? t('own_staging') : ''" @click="selectShot(s)" @dblclick="startRename(s)">{{ s.name }}</button>
        </template>
        <button class="ui-icon-btn sm" :disabled="!project.doc" :title="t('shot_add')" @click="fetchNui('shotAdd', {})"><Icon name="plus" :size="10" /></button>
      </div>
      <template v-if="shot">
        <button class="ui-icon-btn sm" :title="t('shot_duplicate')" @click="fetchNui('shotDuplicate', { id: shot.id })"><Icon name="copy" :size="10" /></button>
        <button class="ui-icon-btn sm danger-h" :title="t('shot_delete')" @click="fetchNui('shotDelete', { id: shot.id })"><Icon name="trash" :size="10" /></button>
        <div class="sep" style="width: 1px; height: 18px; background: var(--stroke-2)" />
        <button class="ui-icon-btn sm" :title="t('key_prev')" :disabled="!keys.length" @click="jump(-1)">&lsaquo;</button>
        <button class="ui-icon-btn" :class="{ on: playing }" :title="t('play')" @click="togglePlay"><Icon :name="playing ? 'pause' : 'play'" /></button>
        <button class="ui-icon-btn sm" :title="t('key_next')" :disabled="!keys.length" @click="jump(1)">&rsaquo;</button>
        <button class="ui-icon-btn" :title="t('stop')" @click="fetchNui('stop')"><Icon name="stop" /></button>
        <button class="ui-icon-btn" :class="{ on: shot.loop }" :title="t('loop')" @click="fetchNui('shotUpdate', { id: shot.id, patch: { loop: !shot.loop } })"><Icon name="loop" /></button>
        <button class="ui-icon-btn accent-h" :title="t('add_key')" @click="addKey"><Icon name="key" /></button>
        <button class="ui-icon-btn rec-btn" :title="t('rec_shot')" :disabled="shot.keys.length < 2" @click="fetchNui('recordShot')"><Icon name="record" /></button>
        <button class="ui-btn small ghost rec-all" :title="t('rec_all_tip')" @click="fetchNui('recordAll')"><Icon name="record" :size="10" />{{ t('rec_all') }}</button>
        <button class="ui-btn small rec-all" :class="session.state.sequence ? 'accent' : 'ghost'" :title="t('play_all_tip')" @click="fetchNui(session.state.sequence ? 'stop' : 'playAll')"><Icon :name="session.state.sequence ? 'stop' : 'play'" :size="10" />{{ t('play_all') }}</button>
        <span class="tl-time">{{ fmtTime(headT) }}</span>
        <span class="tl-of">/</span>
        <input class="cine-input tl-dur" :value="project.duration.toFixed(1)" :disabled="keys.length < 2" :title="t('shot_length')" :aria-label="t('shot_length')" inputmode="decimal" @keydown.enter="$event.target.blur()" @change="commitLength" />
        <button class="ui-icon-btn sm" :title="t('zoom_out')" @click="zoom(0.8)">-</button>
        <button class="ui-icon-btn sm" :title="t('zoom_in')" @click="zoom(1.25)">+</button>
        <button class="ui-icon-btn sm" :title="t('zoom_fit')" :disabled="project.duration <= 0" @click="fit">&harr;</button>
        <button class="ui-icon-btn sm" :title="t('tl_tips')" @click="ui.helpOpen = !ui.helpOpen"><Icon name="help" :size="10" /></button>
      </template>
    </div>

    <div v-if="!shot" class="empty" style="margin: 0 12px 12px">{{ project.doc ? t('no_shots') : t('no_project') }}</div>
    <div v-else ref="scroller" class="tl-scroll" @wheel.prevent="onWheel">
      <div ref="canvas" class="tl-canvas" :style="{ width: width + 'px' }">
        <div class="tl-ruler" @pointerdown="rulerDown" @pointermove="rulerMove" @pointerup="rulerUp" @pointercancel="rulerUp">
          <div v-for="s in ticks" :key="s" class="tl-tick" :style="{ left: s * px + 'px' }">{{ s }}s</div>
        </div>
        <div class="tl-lane" :style="{ top: '26px' }" @dblclick.self="addKeyAt">
          <span class="tl-lane-label">{{ t('lane_camera') }}</span>
          <div v-if="shot.fadeIn > 0" class="tl-fade in" :style="{ left: '0px', width: shot.fadeIn * px + 'px' }" />
          <div v-if="shot.fadeOut > 0" class="tl-fade out" :style="{ left: Math.max(0, project.duration - shot.fadeOut) * px + 'px', width: shot.fadeOut * px + 'px' }" />
          <template v-for="(k, i) in keys" :key="k.id">
            <div v-if="k.hold > 0" class="tl-hold" :style="{ left: k.t * px + 'px', width: k.hold * px + 'px' }" />
            <button class="tl-key" :class="{ sel: k.id === ui.selKeyId, shk: !!k.shake }" :style="{ left: k.t * px + 'px' }" :title="k.t.toFixed(1) + 's'"
              @pointerdown="keyDown(k, $event)" @pointermove="keyMove(k, $event)" @pointerup="keyUp" @pointercancel="keyUp" />
            <span class="tl-num" :class="{ sel: k.id === ui.selKeyId }" :style="{ left: k.t * px + 'px' }">{{ i + 1 }}</span>
          </template>
        </div>
        <div class="tl-lane" :style="{ top: '62px' }">
          <span class="tl-lane-label">{{ t('lane_env') }}</span>
          <button v-for="k in envKeys" :key="k.id" class="tl-key env" :class="{ sel: k.id === ui.selKeyId }" :style="{ left: k.t * px + 'px' }" :title="k.t.toFixed(1) + 's'" @click="ui.selKeyId = k.id; fetchNui('keyGoto', { shotId: shot.id, keyId: k.id })" />
        </div>
        <div v-if="movers.length" class="tl-lane actors" :style="{ top: '98px' }">
          <span class="tl-lane-label">{{ t('lane_actors') }}</span>
          <div v-for="a in movers" :key="a.id" class="tl-move-row">
            <button class="tl-move" :class="{ sel: ui.selActorIds.includes(a.id), late: late(a) }" :style="{ left: startOf(a) * px + 'px', width: Math.max(14, timeOf(a) * px) + 'px' }"
              :title="a.name + ': ' + startOf(a).toFixed(1) + 's + ' + timeOf(a).toFixed(1) + 's' + (late(a) ? ' (' + t('move_late') + ')' : '')"
              @pointerdown="moveDown(a, $event)" @pointermove="moveMove(a, $event)" @pointerup="moveUp(a)" @pointercancel="moveUp(a)">{{ a.name }}</button>
          </div>
        </div>
        <div v-if="bubbleT !== null" class="tl-bubble" :style="{ left: bubbleT * px + 'px' }">{{ bubbleT.toFixed(2) }}s</div>
        <div class="tl-head" :style="{ left: headT * px + 'px' }" />
      </div>
    </div>
  </div>
</template>
