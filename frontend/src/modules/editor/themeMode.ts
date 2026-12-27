import { ref, type Ref } from 'vue'

let sharedDarkRef: Ref<boolean> | null = null
let observer: MutationObserver | null = null

/**
 * Shared singleton reactive dark-mode state backed by a single MutationObserver
 * on document.documentElement, avoiding one observer per code block instance.
 */
export function useSharedDarkMode(): Ref<boolean> {
  if (!sharedDarkRef) {
    const initial = typeof document !== 'undefined' && document.documentElement.dataset.mode === 'dark'
    sharedDarkRef = ref(initial)
    if (typeof document !== 'undefined' && typeof MutationObserver !== 'undefined') {
      observer = new MutationObserver(() => {
        if (sharedDarkRef) {
          sharedDarkRef.value = document.documentElement.dataset.mode === 'dark'
        }
      })
      observer.observe(document.documentElement, { attributes: true, attributeFilter: ['data-mode'] })
    }
  }
  return sharedDarkRef
}

export function disconnectSharedDarkModeForTests() {
  observer?.disconnect()
  observer = null
  sharedDarkRef = null
}
