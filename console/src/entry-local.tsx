import { createRoot } from 'react-dom/client'
import Console from './ui/Console'
import { SimulationAdapter } from './simulation'
import { RestAdapter } from './rest'
import './base.css'

createRoot(document.getElementById('root')!).render(<Console simulation={new SimulationAdapter()} live={new RestAdapter()} />)
