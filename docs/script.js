(() => {
  const demo = document.getElementById('demo');
  const strip = document.getElementById('strip');
  const cards = Array.from(document.querySelectorAll('.window-card'));
  const hudDots = Array.from(document.querySelectorAll('.hud-dot'));
  const status = document.getElementById('demo-status');
  const prevButton = document.getElementById('demo-prev');
  const nextButton = document.getElementById('demo-next');

  let active = Math.min(1, cards.length - 1);
  let lastInteraction = Date.now();
  let autoTimer = null;
  const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  function render() {
    if (!strip || !cards.length) return;
    cards.forEach((card, index) => {
      card.classList.toggle('is-active', index === active);
      card.setAttribute('aria-hidden', index === active ? 'false' : 'true');
    });
    hudDots.forEach((dot, index) => {
      dot.classList.toggle('active', index === active);
    });
    if (status) {
      const label = cards[active].dataset.app || 'Window';
      status.textContent = `Active: ${label}`;
    }
    const container = strip.parentElement;
    if (!container) return;
    const card = cards[active];
    const target = card.offsetLeft - (container.clientWidth - card.offsetWidth) / 2;
    const maxScroll = Math.max(0, strip.scrollWidth - container.clientWidth);
    const x = Math.min(Math.max(target, 0), maxScroll);
    strip.style.transform = `translate3d(${-x}px, 0, 0)`;
  }

  function go(delta) {
    if (!cards.length) return;
    active = (active + delta + cards.length) % cards.length;
    lastInteraction = Date.now();
    render();
  }

  prevButton?.addEventListener('click', () => go(-1));
  nextButton?.addEventListener('click', () => go(1));

  demo?.addEventListener('keydown', (event) => {
    if (event.key === 'ArrowLeft' || event.key === 'h' || event.key === 'H') {
      event.preventDefault();
      go(-1);
    } else if (event.key === 'ArrowRight' || event.key === 'l' || event.key === 'L') {
      event.preventDefault();
      go(1);
    }
  });

  demo?.addEventListener('pointerenter', () => { lastInteraction = Date.now(); });

  window.addEventListener('resize', render);
  render();

  if (!reducedMotion) {
    autoTimer = window.setInterval(() => {
      if (document.hidden) return;
      if (Date.now() - lastInteraction < 4500) return;
      go(1);
    }, 3800);
  }

  // Copy buttons
  document.querySelectorAll('.copy-btn').forEach((button) => {
    button.addEventListener('click', async () => {
      const text = button.getAttribute('data-copy') || '';
      try {
        await navigator.clipboard.writeText(text);
        const previous = button.textContent;
        button.textContent = 'Copied!';
        setTimeout(() => { button.textContent = previous; }, 1600);
      } catch {
        button.textContent = 'Select & copy';
        setTimeout(() => { button.textContent = 'Copy'; }, 1600);
      }
    });
  });

  // Scroll reveal
  const revealItems = document.querySelectorAll('.reveal');
  if (reducedMotion || !('IntersectionObserver' in window)) {
    revealItems.forEach((item) => item.classList.add('is-visible'));
  } else {
    const observer = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          entry.target.classList.add('is-visible');
          observer.unobserve(entry.target);
        }
      });
    }, { threshold: 0.12, rootMargin: '0px 0px -40px 0px' });
    revealItems.forEach((item, index) => {
      item.style.transitionDelay = `${Math.min(index % 3, 2) * 70}ms`;
      observer.observe(item);
    });
  }
})();
