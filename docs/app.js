(() => {
  const header = document.querySelector("[data-head]");
  const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const updateHeader = () => {
    if (!header) return;
    header.classList.toggle("is-scrolled", window.scrollY > 10);
  };
  updateHeader();
  window.addEventListener("scroll", updateHeader, { passive: true });

  const revealItems = [...document.querySelectorAll("[data-reveal]")];
  if (!reduceMotion && "IntersectionObserver" in window) {
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (!entry.isIntersecting) continue;
          entry.target.classList.add("is-visible");
          observer.unobserve(entry.target);
        }
      },
      { threshold: 0.12, rootMargin: "0px 0px -7% 0px" }
    );
    for (const item of revealItems) observer.observe(item);
  } else {
    for (const item of revealItems) item.classList.add("is-visible");
  }

  const dialog = document.querySelector("[data-lightbox]");
  const dialogImage = document.querySelector("[data-lightbox-image]");
  const dialogCaption = document.querySelector("[data-lightbox-caption]");
  const closeButton = document.querySelector("[data-lightbox-close]");
  const shots = [...document.querySelectorAll(".shot")];

  const closeLightbox = () => {
    if (!dialog || !dialog.open) return;
    dialog.close();
  };

  for (const shot of shots) {
    shot.addEventListener("click", () => {
      if (!dialog || !dialogImage || !dialogCaption) return;
      const source = shot.dataset.full;
      const caption = shot.dataset.caption || "";
      if (!source) return;
      dialogImage.src = source;
      dialogImage.alt = caption;
      dialogCaption.textContent = caption;
      document.body.classList.add("no-scroll");
      dialog.showModal();
    });
  }

  closeButton?.addEventListener("click", closeLightbox);

  dialog?.addEventListener("click", (event) => {
    if (event.target === dialog) closeLightbox();
  });

  dialog?.addEventListener("close", () => {
    document.body.classList.remove("no-scroll");
  });

  const year = document.querySelector("[data-year]");
  if (year) year.textContent = String(new Date().getFullYear());
})();
