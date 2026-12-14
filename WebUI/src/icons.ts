import formats from './generated/formats.json';
import { Item } from './dav';

function extensionOf(name: string): string {
  const dot = name.lastIndexOf('.');
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : '';
}

export function iconFor(item: Item): string {
  const type = extensionOf(item.name).replace(/[^a-z0-9]/g, '');
  return `/_fila/icon-${item.isFolder ? 'dir' : 'file'}${type ? '-' + type : ''}.png`;
}

export function hasThumbnail(item: Item): boolean {
  const format = (formats as Record<string, string>)[extensionOf(item.name)];
  return !item.isFolder && (format === 'image' || format === 'video' || format === 'pdf');
}
