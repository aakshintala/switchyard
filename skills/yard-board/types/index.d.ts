export type Watch = { role: string; db: string; last: number } | null

declare module 'claude-code' {
  interface PluginState {
    'yard-board': { watch: Watch }
  }
}
