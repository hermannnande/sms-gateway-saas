# SMSenvoie 1.3.34+81 — alternance aléatoire équilibrée

Dans Nouvelle campagne, choisir Deux SIM en alternance puis activer Alternance aléatoire équilibrée. L’option est désactivée par défaut. Les bornes proposées sont 3 et 8, modifiables et inclusives. Les campagnes existantes gardent leurs paramètres.

Pour POST /api/v1/sms, indiquer device_id, sim_batch_size pour le minimum et sim_batch_max pour le maximum. Garder sim_rotation_id et les mêmes paramètres entre appels pour poursuivre une série. Omettre sim_batch_max pour garder un seuil fixe.

Le serveur calcule deux longueurs pseudo-aléatoires à partir de la campagne ou du compteur partagé et du numéro de cycle. Les deux séries suivantes compensent les écarts. Chaque SIM totalise minimum + maximum envois par cycle de quatre séries. Le dernier cycle peut rester incomplet. Les échecs et interruptions ne changent pas les bornes. Les règles de priorité API de la version 1.3.33 restent en vigueur.

La migration balanced-sim-20261216.json s’applique après sim-rotation-20261216.json. Publier ensuite le site avec le manifeste et l’APK signée. Aucun changement d’Edge Function.

Tests locaux réussis avec PostgreSQL embarqué (20), le web (29) et Flutter (74 hors test de compteur de démonstration). Le contrôle TypeScript retrouve les 21 erreurs préexistantes. Build Next.js réussi, trois APK compilées. Aucun SMS réel envoyé. Test radio à réaliser uniquement avec autorisation.

APK arm64 2081 · SHA-256 a8611fa246b595a0343c9af25e26810357f0e0dd8e5b766aebc21292b7be79f8
