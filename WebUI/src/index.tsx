import { createRoot } from 'react-dom/client';
import { App } from './App';
import { lang } from './i18n';
import markLight from './generated/mark-light-2x.png';
import markDark from './generated/mark-dark-2x.png';
import touchIcon from './generated/mark-light-3x.png';
import './styles.css';

document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en';

for (const [href, media, rel] of [
  [markLight, '(prefers-color-scheme: light)', 'icon'],
  [markDark, '(prefers-color-scheme: dark)', 'icon'],
  [touchIcon, '', 'apple-touch-icon'],
]) {
  const link = Object.assign(document.createElement('link'), { rel, href });
  if (media) link.media = media;
  document.head.append(link);
}

createRoot(document.getElementById('root')!).render(<App />);
