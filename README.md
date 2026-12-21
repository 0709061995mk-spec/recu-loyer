# Gestion des loyers

Application web légère en HTML, CSS et JavaScript, avec Supabase pour l’authentification et les données. Aucun outil de compilation n’est nécessaire.

## Installation

1. Créez un projet Supabase et ouvrez son éditeur SQL.
2. Pour une **nouvelle base**, exécutez une seule fois [`schema.sql`](./schema.sql). Il crée les tables, les fonctions, les politiques RLS et les droits nécessaires.
3. Pour une **base déjà utilisée**, sauvegardez-la puis examinez et exécutez [`migration.sql`](./migration.sql) dans l’éditeur SQL du projet. La migration est transactionnelle : elle s’arrête si elle détecte des numéros de reçu dupliqués ou des montants/dates incompatibles. Elle ne corrige pas les doublons.
4. Dans `config.js`, renseignez l’URL du projet Supabase et sa clé publishable (ou l’ancienne clé `anon`). Ne mettez jamais une clé `service_role` dans les fichiers du navigateur.
5. Dans Supabase, configurez les URL d’authentification autorisées pour l’adresse où l’application sera hébergée. Les liens de confirmation et de récupération doivent revenir vers `index.html`.
6. Hébergez les fichiers `index.html`, `admin.html`, `auth-ui.js`, `config.js` et `style.css` sur un serveur statique ou ouvrez `index.html` pour un essai local. L’application nécessite une connexion Internet pour Supabase, jsPDF et les polices chargées par CDN.
7. Créez un compte depuis l’application. Pour désigner le compte administrateur, exécutez manuellement la requête commentée à la fin de `schema.sql`, après avoir remplacé l’adresse e-mail. Cette étape est réservée au propriétaire du projet.

## Déploiement de la base existante

1. Exportez une sauvegarde et vérifiez les données existantes.
2. Vérifiez d’abord les doublons de `(owner_id, receipt_no)` et les valeurs incompatibles signalées par la migration. Corrigez les doublons manuellement, avec une décision explicite, avant de relancer.
3. Exécutez `migration.sql` une seule fois sur la base cible. Ne l’exécutez pas sur la production sans sauvegarde et revue préalable.
4. Déployez ensuite les fichiers web modifiés. Le schéma SQL est la référence pour une installation vierge ; ne l’exécutez pas sur une base existante.

La migration initialise l’historique des loyers au mois courant avec les montants actuellement enregistrés : les anciens montants mensuels ne peuvent pas être reconstitués s’ils n’étaient pas conservés auparavant. Les locataires déjà inactifs reçoivent la date du jour comme date d’archivage, faute de date historique.

## Vérifications manuelles

- Créer un locataire, vérifier son affichage, puis créer plus de 1 000 locataires et paiements afin de confirmer le chargement paginé complet.
- Créer plusieurs paiements pour un même propriétaire et une même année, vérifier que les reçus suivent `R-AAAA-0001` sans doublon, puis vérifier le changement d’année.
- Modifier le loyer et les charges avec un mois d’effet futur : les mois précédents doivent garder leur ancien montant dans le tableau, les relances et les PDF.
- Archiver un locataire : il doit rester visible sur les mois antérieurs à son archivage et ne plus apparaître dans les mois suivants.
- Annuler un paiement avec un motif, vérifier qu’il reste dans l’historique, qu’il ne compte plus dans les totaux/statuts et qu’aucun reçu ne peut être généré. Vérifier qu’un motif vide est refusé.
- Vérifier que les contraintes refusent un paiement nul ou négatif, un loyer/charges négatifs et un jour d’échéance hors de 1 à 28.
- Tester les politiques avec deux comptes différents : chaque propriétaire ne doit accéder qu’à ses propres locataires, paiements et historique de loyers.
