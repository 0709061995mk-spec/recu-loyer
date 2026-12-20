// Outils communs aux écrans d'authentification.
(() => {
  const escapeHtml = value => String(value ?? '').replace(/[&<>"']/g, char => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  }[char]));

  const messages = {
    invalid_credentials: 'E-mail ou mot de passe incorrect. Vérifiez vos informations ou créez un compte.',
    email_not_confirmed: 'Votre e-mail n’est pas encore confirmé. Ouvrez le message de confirmation reçu.',
    user_already_exists: 'Un compte existe déjà avec cet e-mail. Connectez-vous ou utilisez « Mot de passe oublié ».',
    weak_password: 'Mot de passe trop faible (8 caractères minimum).',
    validation_failed: 'Adresse e-mail invalide.',
    over_request_rate_limit: 'Trop de tentatives. Patientez quelques minutes puis réessayez.',
    over_email_send_rate_limit: 'Trop de tentatives. Patientez quelques minutes puis réessayez.',
    signup_disabled: 'Les inscriptions sont fermées pour le moment.',
    otp_expired: 'Ce lien a expiré ou a déjà été utilisé. Connectez-vous, ou demandez un nouveau lien.'
  };

  function frenchAuthError(error) {
    const code = String(error?.code || '').toLowerCase();
    const message = String(error?.message || error || '').trim();
    const lower = `${error?.name || ''} ${message}`.toLowerCase();
    if (messages[code]) return messages[code];
    if (code === 'email_address_invalid' || /invalid email|email address.*invalid/.test(lower)) return messages.validation_failed;
    if (/invalid login credentials/.test(lower)) return messages.invalid_credentials;
    if (/email not confirmed/.test(lower)) return messages.email_not_confirmed;
    if (/user already registered|user already exists/.test(lower)) return messages.user_already_exists;
    if (/password.*(weak|short)|weak password/.test(lower)) return messages.weak_password;
    if (/too many requests|rate limit/.test(lower)) return messages.over_request_rate_limit;
    if (/signup.*disabled|signups not allowed/.test(lower)) return messages.signup_disabled;
    if (/otp_expired|expired.*(token|link)|invalid.*(token|link)/.test(lower)) return messages.otp_expired;
    if (error instanceof TypeError || /failed to fetch|authretryablefetcherror|networkerror/.test(lower)) {
      return 'Impossible de joindre le serveur. Vérifiez votre connexion internet.';
    }
    return `Une erreur est survenue : ${message || 'Veuillez réessayer.'}`;
  }

  function passwordField(id, label, autocomplete = 'new-password') {
    const safeId = escapeHtml(id);
    const safeAutocomplete = autocomplete === 'current-password' ? autocomplete : 'new-password';
    return `<div class="password-field">
      <label for="${safeId}">${escapeHtml(label)}</label>
      <div class="password-control">
        <input id="${safeId}" type="password" autocomplete="${safeAutocomplete}">
        <button class="password-toggle" type="button" data-toggle-password="${safeId}"
          aria-label="Afficher le mot de passe" aria-pressed="false" aria-controls="${safeId}">Afficher</button>
      </div>
    </div>`;
  }

  function showMessage(element, text, type = 'error') {
    if (typeof element === 'string') element = document.querySelector(element);
    if (!element) return;
    element.textContent = text || '';
    element.className = `auth-message auth-message-${type}`;
    element.setAttribute('role', type === 'success' ? 'status' : type === 'info' ? 'status' : 'alert');
    element.hidden = !text;
  }

  function bindPasswordToggles(root = document) {
    root.querySelectorAll('[data-toggle-password]').forEach(button => {
      button.addEventListener('click', () => {
        const input = document.getElementById(button.dataset.togglePassword);
        if (!input) return;
        const visible = input.type === 'password';
        input.type = visible ? 'text' : 'password';
        button.textContent = visible ? 'Masquer' : 'Afficher';
        button.setAttribute('aria-label', `${visible ? 'Masquer' : 'Afficher'} le mot de passe`);
        button.setAttribute('aria-pressed', String(visible));
      });
    });
  }

  function errorFromLocation() {
    const params = new URLSearchParams(`${window.location.search.slice(1)}&${window.location.hash.slice(1)}`);
    const code = params.get('error_code') || params.get('error');
    const description = params.get('error_description');
    if (!code && !description) return null;
    return { code: code || '', message: description || code || '' };
  }

  function cleanAuthUrl() {
    const url = new URL(window.location.href);
    ['code', 'error', 'error_code', 'error_description'].forEach(key => url.searchParams.delete(key));
    url.hash = '';
    window.history.replaceState(null, '', url.pathname + url.search);
  }

  window.AuthUI = { passwordField, frenchAuthError, showMessage, bindPasswordToggles, errorFromLocation, cleanAuthUrl };
})();
