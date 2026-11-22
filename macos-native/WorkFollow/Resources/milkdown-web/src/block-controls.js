import { editorViewCtx } from '@milkdown/core';
import { BlockProvider, blockConfig, blockServiceInstance, blockSpec } from '@milkdown/plugin-block';
import heading1Icon from '@tabler/icons/outline/h-1.svg';
import heading2Icon from '@tabler/icons/outline/h-2.svg';
import heading3Icon from '@tabler/icons/outline/h-3.svg';
import heading4Icon from '@tabler/icons/outline/h-4.svg';
import heading5Icon from '@tabler/icons/outline/h-5.svg';
import heading6Icon from '@tabler/icons/outline/h-6.svg';
import { blockRow, settleBlockSelection } from './drag.js';

const headingIcons = [heading1Icon, heading2Icon, heading3Icon, heading4Icon, heading5Icon, heading6Icon];

export function configureBlockControls(ctx, showMenu) {
  ctx.set(blockConfig.key, { filterNodes: (position, node) =>
    !!(blockRow(node) && position.parent.type.name !== 'list_item') });
  ctx.set(blockSpec.key, {
    view(owner) {
      const root = document.getElementById('root');
      const handle = document.createElement('button');
      handle.type = 'button';
      handle.className = 'wf-block-handle';
      handle.title = '段落操作';
      handle.setAttribute('aria-label', '段落操作');
      handle.setAttribute('aria-haspopup', 'menu');
      let glyph;
      const provider = new BlockProvider({
        ctx, content: handle, root,
        getPlacement: () => 'left-start',
        getOffset: () => 4 - (parseFloat(getComputedStyle(root).getPropertyValue('--wf-marker-left')) || 0),
        getPosition({ active }) {
          const row = blockRow(active.node);
          if (!row) return active.el.getBoundingClientRect();
          const icon = row.content.size && row.type.name === 'heading' ? headingIcons[row.attrs.level - 1] : null;
          const next = icon || (row.content.size === 0 ? '+' : '⋮⋮');
          if (glyph !== next) {
            glyph = next;
            if (icon) {
              handle.innerHTML = icon;
              handle.firstElementChild.setAttribute('aria-hidden', 'true');
            } else handle.textContent = glyph;
          }
          handle.setAttribute('aria-label', row.type.name === 'heading' ? `H${row.attrs.level} 段落操作` : '段落操作');
          const rowDOM = active.node.isTextblock ? active.el : active.el.firstElementChild;
          const rect = rowDOM.getBoundingClientRect();
          return new DOMRect(rect.left, rect.top + 1, rect.width, 22);
        },
      });
      handle.addEventListener('dragend', () => {
        const tr = settleBlockSelection(owner.state.tr);
        if (tr.selectionSet) owner.dispatch(tr);
        provider.hide();
      });
      const service = ctx.get(blockServiceInstance.key);
      let active;
      const hide = () => { active = undefined; provider.hide(); };
      handle.addEventListener('click', event => {
        if (!owner.editable || owner.dragging || event.button !== 0 || handle.dataset.show !== 'true' ||
            active?.$pos.doc !== owner.state.doc) return;
        showMenu(active.$pos.pos + (active.node.isTextblock ? 1 : 2), handle);
      });
      root.addEventListener('pointerleave', hide);
      window.addEventListener('resize', hide);
      let attached = false;
      function mount() {
        if (attached || ctx.get(editorViewCtx) !== owner) return;
        root.append(handle);
        service.bind(ctx, message => {
          if (message.type === 'hide') hide();
          else if (!owner.composing) {
            active = message.active;
            provider.show(active);
          }
        });
        service.addEvent(handle);
        handle.draggable = true;
        attached = true;
      }
      queueMicrotask(mount);
      return {
        update(next, previous) {
          if (!next.editable || next.state.doc !== previous.doc) hide();
          mount();
        },
        destroy() {
          root.removeEventListener('pointerleave', hide);
          window.removeEventListener('resize', hide);
          if (attached) {
            service.removeEvent(handle);
            service.unBind();
          }
          provider.destroy();
        },
      };
    },
  });
}
