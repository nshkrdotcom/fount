// Suppress only our own mirrored position, never unrelated input while a frame is pending.
export function synchronizePapers(papers) {
  const mirrored = new WeakMap()
  return ({currentTarget: source}) => {
    const expected = mirrored.get(source)
    mirrored.delete(source)
    if (expected !== undefined && Math.abs(source.scrollTop - expected) < 0.5) return
    const target = papers.find(paper => paper !== source)
    if (!target) return
    const sourceRange = Math.max(0, source.scrollHeight - source.clientHeight)
    const targetRange = Math.max(0, target.scrollHeight - target.clientHeight)
    if (sourceRange === 0 || targetRange === 0) return
    const position = Math.max(0, Math.min(1, source.scrollTop / sourceRange)) * targetRange
    if (Math.abs(target.scrollTop - position) < 0.5) return
    target.scrollTop = position
    mirrored.set(target, target.scrollTop)
  }
}
