// Capture the linked vertex outputs directly in the same MTLBuffers that
// GeaRenderer consumes. Scalar stores avoid Metal's 16-byte float3 padding.
interface FeedbackLayout {
  layout: string
  strides: number[]
  info: { name: string, type: number, size: number }[]
}
export function metalFeedback(layoutFor: (signature: string) => FeedbackLayout, source: string, names: string[], separate: boolean) {
  const fields = new Map<string,string>()
  const outputs = source.match(/struct main0_out\s*\{([^}]*)\}/)?.[1] ?? ''
  for (const m of outputs.matchAll(/\b(\w+)\s+(\w+)\s+\[\[user\(locn(\d+)\)/g)) fields.set(m[2], m[1])
  const entries = Array.from(fields, ([name,type], i) => type+' '+name+' : TEXCOORD'+i+';')
  const layout = layoutFor('struct SPIRV_Cross_Output {'+entries.join(' ')+'};')
  const signature = source.match(/vertex main0_out main0\(([\s\S]*?)\)\s*\{/)
  if (!signature || !source.includes('return out;')) throw Error('Missing Metal vertex entry for feedback')
  const args = signature[1].trim() ? [signature[1]] : []
  const vertex = signature[1].match(/(\w+)\s*\[\[vertex_id\]\]/)?.[1] ?? 'geaVertex'
  const instance = signature[1].match(/(\w+)\s*\[\[instance_id\]\]/)?.[1] ?? 'geaInstance'
  if (vertex === 'geaVertex') args.push('uint geaVertex [[vertex_id]]')
  if (instance === 'geaInstance') args.push('uint geaInstance [[instance_id]]')
  args.push('constant uint* geaCapture [[buffer(29)]]')
  layout.strides.forEach((_,i)=>args.push('device uint* geaOutput'+i+' [[buffer('+(24+i)+')]]'))
  const writes = ['if (geaCapture[0]) {', 'uint geaRow = '+vertex+' - geaCapture[1] + '+instance+' * geaCapture[2];']
  let offset = 0
  for (const [i,varying] of names.entries()) {
    const name = varying === 'gl_Position' ? 'geaFeedbackPosition' : varying
    const type = fields.get(name)
    if (!type) throw Error('Missing Metal vertex output '+name)
    const width = Number(type.match(/(\d)$/)?.[1] ?? 1)
    const columns = Number(type.match(/(\d)x/)?.[1] ?? 1)
    const slot = separate ? i : 0
    if (separate) offset = 0
    for (let column=0;column<columns;column++) for (let j=0;j<width;j++) {
      const field = 'out.'+name+(columns>1?'['+column+']':'')+(width>1?'['+j+']':'')
      writes.push('geaOutput'+slot+'[geaRow * '+layout.strides[slot]/4+' + '+(offset++)+'] = as_type<uint>('+field+');')
    }
  }
  writes.push('}', 'return out;')
  const vs = source.replace(signature[0], 'vertex main0_out main0('+args.join(', ')+') {').replace('return out;',writes.join('\n'))
  // Non-rasterizing Metal pipelines require a void vertex entry.
  const capture = vs.slice(vs.indexOf('vertex main0_out main0('))
    .replace('vertex main0_out main0(', 'vertex void geaCaptureOnly(').replaceAll('return out;', 'return;')
  return {vs:vs+'\n'+capture,layout}
}
