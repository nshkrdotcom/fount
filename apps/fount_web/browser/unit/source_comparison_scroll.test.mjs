import test from 'node:test'
import assert from 'node:assert/strict'
import {synchronizePapers} from '../../assets/js/source_comparison_scroll.mjs'

const paper = (range) => ({scrollHeight: range + 100, clientHeight: 100, scrollTop: 0})

test('reverse input is honored immediately while the mirrored event is pending', () => {
  const left = paper(400), right = paper(800)
  const sync = synchronizePapers([left, right])
  left.scrollTop = 80
  sync({currentTarget: left})
  assert.equal(right.scrollTop, 160)
  right.scrollTop = 300
  sync({currentTarget: right})
  assert.equal(left.scrollTop, 150)
  sync({currentTarget: left})
  sync({currentTarget: right})
  assert.equal(left.scrollTop, 150)
  assert.equal(right.scrollTop, 300)
})

test('a mirrored event cannot feed back a rounded position into the source', () => {
  const left = paper(300), right = paper(200)
  let position = 0
  Object.defineProperty(right, 'scrollTop', {get: () => position, set: value => {position = Math.round(value)}})
  const sync = synchronizePapers([left, right])
  left.scrollTop = 100
  sync({currentTarget: left})
  assert.equal(right.scrollTop, 67)
  sync({currentTarget: right})
  assert.equal(left.scrollTop, 100)
})

test('a hidden or non-scrollable paper does not erase the visible paper position', () => {
  const left = paper(400), right = paper(0)
  const sync = synchronizePapers([left, right])
  left.scrollTop = 80
  sync({currentTarget: right})
  assert.equal(left.scrollTop, 80)
})

test('resized papers use their current scroll ranges on the next input', () => {
  const left = paper(400), right = paper(800)
  const sync = synchronizePapers([left, right])
  right.clientHeight = 500
  left.scrollTop = 80
  sync({currentTarget: left})
  assert.equal(right.scrollTop, 80)
})

test('fractional user movement is distinct from the mirrored position', () => {
  const left = paper(400), right = paper(800)
  const sync = synchronizePapers([left, right])
  left.scrollTop = 80
  sync({currentTarget: left})
  right.scrollTop = 160.25
  sync({currentTarget: right})
  assert.equal(left.scrollTop, 80.125)
})
