// Lazy constructor-keyed singletons for DOMParser and XMLSerializer so hot HTML/SVG sanitizers
// and diagram renderers do not construct fresh native parser/serializer objects per call while
// staying isolated whenever JSDOM/test harnesses swap globals.

let parserCtor: typeof DOMParser | undefined;
let parserInstance: DOMParser | undefined;

/** Returns a shared `DOMParser` for the current `DOMParser` constructor, or `undefined` if unavailable. */
export function sharedDOMParser(): DOMParser | undefined {
  if (typeof DOMParser !== "function") return undefined;
  if (parserCtor !== DOMParser || !parserInstance) {
    parserCtor = DOMParser;
    parserInstance = new DOMParser();
  }
  return parserInstance;
}

let serializerCtor: typeof XMLSerializer | undefined;
let serializerInstance: XMLSerializer | undefined;

/** Returns a shared `XMLSerializer` for the current `XMLSerializer` constructor. */
export function sharedXMLSerializer(): XMLSerializer {
  if (serializerCtor !== XMLSerializer || !serializerInstance) {
    serializerCtor = XMLSerializer;
    serializerInstance = new XMLSerializer();
  }
  return serializerInstance;
}
